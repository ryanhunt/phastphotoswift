import Foundation
import Network
import os
import PhastPhotoProtocol

/// Wi-Fi transport: Epson's "IS" framing over TCP port 1865 (docs/PROTOCOL.md §1).
///
/// Apps need local network access: on iOS add `NSLocalNetworkUsageDescription` and `_scanner._tcp` under
/// `NSBonjourServices` to the Info.plist; sandboxed Mac apps need the `com.apple.security.network.client`
/// entitlement.
public actor NetworkTransport: ScannerTransport {
    nonisolated let startSerial: String?
    public nonisolated let endpoint: NWEndpoint
    /// Longest wait for a connection or for any one reply.
    public nonisolated let timeout: Duration
    public nonisolated let pollInterval: Duration
    /// Conservative interval used in the FF-680W hardware check.
    public nonisolated let maintenanceModeDelay: Duration? = .milliseconds(500)

    /// The hello from the last ``open()``. While another client holds the scanner it names that client.
    public private(set) var hello: ScannerHello?

    /// The connection that holds the scanner's lock.
    private var connection: NWConnection?
    /// The one attempt at taking the lock, while it runs. Its connection isn't open to anyone yet.
    private var pendingClaim: Claim?
    /// Calls to ``close()`` waiting for that attempt to end.
    private var claimWaiters: [CheckedContinuation<Void, Never>] = []
    private let queue = DispatchQueue(label: "PhastPhotoScanner.NetworkTransport")

    /// - Parameter endpoint: a Bonjour service from ``ScannerDiscovery`` or a host and port.
    public init(endpoint: NWEndpoint, timeout: Duration = .seconds(60), pollInterval: Duration = .milliseconds(50)) {
        self.init(startEndpoint: endpoint, serial: nil, timeout: timeout, pollInterval: pollInterval)
    }

    init(startEndpoint endpoint: NWEndpoint, serial: String?, timeout: Duration = .seconds(60),
         pollInterval: Duration = .milliseconds(50)) {
        self.startSerial = serial
        self.endpoint = endpoint
        self.timeout = timeout
        self.pollInterval = pollInterval
    }

    public init(host: String, port: UInt16 = ISPacket.port, timeout: Duration = .seconds(60)) {
        self.init(endpoint: .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!), timeout: timeout)
    }

    /// Connect and lock the scanner; does nothing if that is done already. While another call is still at it this
    /// throws ``ScannerError/sessionBusy``: ``ScannerSession`` is what shares one attempt between callers.
    ///
    /// Cancelling the task, or ``close()``, ends the attempt with a `CancellationError`. Once the lock is on its way
    /// the scanner's answer is awaited first, so that the scanner can be unlocked again.
    public func open() async throws {
        guard pendingClaim == nil else { throw ScannerError.sessionBusy }
        guard connection == nil else { return }
        try await claim(.lock())
    }

    /// Read the scanner's unsolicited greeting on a separate connection. Never send a lock.
    func readAvailability() async throws -> ScannerHello.Availability {
        let conn = NWConnection(to: endpoint, using: Self.parameters(for: endpoint, timeout: timeout))
        defer { conn.cancel() }
        return try await greeting(on: conn).availability
    }

    private func greeting(on conn: NWConnection, claim: Claim? = nil) async throws -> ScannerHello {
        try await guarded(conn) { limit in
            try await Self.start(conn, queue: queue, limit: limit, claim: claim)
            let first = try await Self.receivePacket(conn, maximumLength: 1024)
            guard first.type == .hello else { throw ScannerError.unexpectedPacket(type: first.type.rawValue) }
            return ScannerHello(payload: first.payload)
        }
    }

    private func claim(_ lock: ISPacket) async throws {
        let conn = NWConnection(to: endpoint, using: Self.parameters(for: endpoint, timeout: timeout))
        let claim = Claim(conn)
        pendingClaim = claim
        defer {
            pendingClaim = nil
            let waiting = claimWaiters
            claimWaiters = []
            for waiter in waiting { waiter.resume() }
        }
        do {
            try await withTaskCancellationHandler {
                let hello = try await greeting(on: conn, claim: claim)
                self.hello = hello
                try claim.willLock()
                let answer: Result<ISPacket, Error>
                do {
                    answer = .success(try await guarded(conn) { _ in
                        try await Self.send(lock, on: conn)
                        return try await Self.receivePacket(conn, maximumLength: 1)
                    })
                } catch {
                    answer = .failure(error)
                }
                if let failure = Self.lockFailure(answer, hello: hello) { throw failure }
            } onCancel: {
                claim.giveUp()
            }
            connection = conn
            if claim.isGivenUp {
                try? await release()
                throw CancellationError()
            }
        } catch {
            conn.cancel()
            if claim.isGivenUp { throw CancellationError() }
            // A network error during the hello (a reset, a closed socket) means the scanner couldn't be reached:
            // report it like a failed connect rather than as a raw NWError.
            if error is ScannerError || error is CancellationError { throw error }
            throw ScannerError.connectionFailed(error.localizedDescription)
        }
    }

    /// Why the scanner isn't locked now, or nil if it is. It is in use only if it said so: in its hello, with a NAK, or by
    /// closing the connection instead of answering, as a busy scanner does. One that says nothing, or something else, has
    /// another problem, and "in use" would send people looking for a client that isn't there.
    static func lockFailure(_ answer: Result<ISPacket, Error>, hello: ScannerHello) -> Error? {
        let granted = ISPacket(type: ISPacketType.lock.reply, payload: Data([ESCI2.acknowledge]))
        let refused = ISPacket(type: ISPacketType.lock.reply, payload: Data([0x15]))  // NAK
        if case .success(granted) = answer { return nil }
        if case .busy = hello.availability { return ScannerError.busy(holder: hello.holderAddress) }
        if let holder = hello.holderAddress { return ScannerError.busy(holder: holder) }
        switch answer {
        case .success(refused), .failure(ScannerError.connectionClosed), .failure(NWError.posix(.ECONNRESET)),
             .failure(NWError.posix(.ECONNABORTED)), .failure(NWError.posix(.EPIPE)), .failure(NWError.posix(.ENOTCONN)):
            return ScannerError.busy(holder: nil)
        case .success(let reply) where reply.type != granted.type:
            return ScannerError.unexpectedPacket(type: reply.type.rawValue)
        case .success, .failure(is ProtocolError):
            return ScannerError.connectionFailed("The scanner sent an invalid reply to the lock.")
        case .failure(let error):
            return error
        }
    }

    public func transfer(_ chunks: [Data], replyLength: Int) async throws -> Data {
        let escI = chunks.reduce(into: Data()) { $0.append($1) }
        return try await exchange(.data(escI, replyLength: replyLength))
    }

    /// Each NetScan request owns a fresh short lock. Finish the current frame even on
    /// cancellation so we can still unlock, but never report success after cancellation.
    func perform(_ step: FF680WJobControl) async throws {
        guard pendingClaim == nil, connection == nil else { throw ScannerError.sessionBusy }
        try Task.checkCancellation()
        try await claim(FF680WJobControl.lock)
        do {
            try Task.checkCancellation()
            // Drain small malformed frames too, so unlock stays in sync.
            let reply = try await exchange(step.request, maximumReplyLength: 1024)
            guard reply.count == step.replyLength else {
                throw ScannerError.connectionFailed("Invalid Wi-Fi Start job reply length.")
            }
            try await release()
            try Task.checkCancellation()
        } catch {
            await close()
            throw error
        }
    }

    private func exchange(_ request: ISPacket, maximumReplyLength: Int? = nil) async throws -> Data {
        guard let conn = connection else { throw ScannerError.notConnected }
        return try await guarded(conn) { _ in
            try await Self.send(request, on: conn)
            let reply = try await Self.receivePacket(conn, maximumLength: maximumReplyLength)
            guard reply.type == request.type.reply else {
                throw ScannerError.unexpectedPacket(type: reply.type.rawValue)
            }
            return reply.payload
        }
    }

    /// Unlock the scanner and disconnect. An ``open()`` still under way is given up, and this returns once it has ended.
    public func close() async {
        if let pendingClaim {
            pendingClaim.giveUp()
            await withCheckedContinuation { claimWaiters.append($0) }
        } else {
            try? await release()
        }
    }

    // For tests: whether an attempt was given up and hasn't ended yet.
    var isAbandoningClaim: Bool { pendingClaim?.isGivenUp ?? false }

    private func release() async throws {
        guard let conn = connection else { throw ScannerError.notConnected }
        connection = nil
        defer { conn.cancel() }
        let reply = try await guarded(conn) { _ in
            try await Self.send(.unlock(), on: conn)
            return try await Self.receivePacket(conn, maximumLength: 0)
        }
        guard reply.type == ISPacketType.unlock.reply else {
            throw ScannerError.unexpectedPacket(type: reply.type.rawValue)
        }
    }

    // MARK: - Connection plumbing

    /// Runs `operation`, cancelling the connection if it takes longer than ``timeout``. The timer is a
    /// dispatch callback rather than a child task, so cancelling the calling task never leaves an exchange
    /// half done: a session has to stay in step with the scanner to send `CAN ` and `FIN `.
    private func guarded<T>(_ conn: NWConnection, _ operation: (TimeLimit) async throws -> T) async throws -> T {
        let limit = TimeLimit(conn, queue: queue, after: timeout)
        defer { limit.stop() }
        do {
            return try await operation(limit)
        } catch {
            if limit.isOver {
                if connection === conn { connection = nil }
                throw ScannerError.timedOut
            }
            throw error
        }
    }

    /// TCP with Nagle off (small request/reply exchanges), preferring IPv4: Bonjour names also resolve to IPv6
    /// link-local addresses, and a session over IPv6 once left a lock that couldn't be seen.
    static func parameters(for endpoint: NWEndpoint, timeout: Duration) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = max(1, Int(timeout.components.seconds))
        let parameters = NWParameters(tls: nil, tcp: tcp)
        var isIPv6Literal = false
        if case .hostPort(let host, _) = endpoint, case .ipv6 = host { isIPv6Literal = true }
        if !isIPv6Literal, let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }
        return parameters
    }

    /// Cancelling the task ends this with a `CancellationError`, and `limit` ends it with ``ScannerError/connectionClosed``.
    static func start(_ conn: NWConnection, queue: DispatchQueue, limit: TimeLimit, claim: Claim? = nil) async throws {
        try await StartWait.run { wait in
            guard limit.covers(wait) else { return }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    wait.end(.success(()))
                case .waiting(let error), .failed(let error):
                    wait.end(.failure(ScannerError.connectionFailed(error.localizedDescription)))
                case .cancelled:
                    wait.end(.failure(ScannerError.connectionClosed))
                default:
                    break
                }
            }
            guard let claim else { return conn.start(queue: queue) }
            if !claim.start(on: queue) { wait.end(.failure(CancellationError())) }
        } onCancel: {
            if let claim { claim.giveUp() } else { conn.cancel() }
        }
    }

    static func send(_ packet: ISPacket, on conn: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            conn.send(content: packet.encoded, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    static func receivePacket(_ conn: NWConnection, maximumLength: Int? = nil) async throws -> ISPacket {
        let header = try await receive(exactly: ISPacket.headerLength, from: conn)
        let (type, length) = try ISPacket.parseHeader(header)
        if let maximumLength, length > maximumLength {
            throw ScannerError.connectionFailed("The scanner sent an oversized IS reply.")
        }
        let payload = length > 0 ? try await receive(exactly: length, from: conn) : Data()
        return ISPacket(type: type, payload: payload)
    }

    static func receive(exactly count: Int, from conn: NWConnection) async throws -> Data {
        var data = Data(capacity: count)  // image blocks can be large
        while data.count < count {
            let wanted = count - data.count
            let chunk: Data = try await withCheckedThrowingContinuation { continuation in
                conn.receive(minimumIncompleteLength: 1, maximumLength: wanted) { content, _, isComplete, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let content, !content.isEmpty {
                        continuation.resume(returning: content)
                    } else if isComplete {
                        continuation.resume(throwing: ScannerError.connectionClosed)
                    } else {
                        continuation.resume(returning: Data())
                    }
                }
            }
            data.append(chunk)
        }
        return data
    }
}

/// Waits for a Network.framework object to start. One that is cancelled before it starts may never tell its state
/// handler, not even when it is cancelled again, so a cancelled task ends the wait itself.
final class StartWait: Sendable {
    private struct State {
        var result: Result<Void, Error>?
        var continuation: CheckedContinuation<Void, Error>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// `start` sets the state handler and starts the object. It isn't called if the task is cancelled by then.
    /// A cancelled task always gets a `CancellationError`, even if `onCancel` makes the object report its end first.
    static func run(_ start: (StartWait) -> Void, onCancel: @escaping @Sendable () -> Void) async throws {
        let wait = StartWait()
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    if wait.begin(continuation) { start(wait) }
                }
            } onCancel: {
                onCancel()
                wait.end(.failure(CancellationError()))
            }
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

    /// The first result counts; later ones are ignored.
    func end(_ result: Result<Void, Error>) {
        let continuation = state.withLock { state in
            guard state.result == nil else { return CheckedContinuation<Void, Error>?.none }
            state.result = result
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume(with: result)
    }

    /// False if the wait has ended already.
    private func begin(_ continuation: CheckedContinuation<Void, Error>) -> Bool {
        let result = state.withLock { state in
            if state.result == nil { state.continuation = continuation }
            return state.result
        }
        guard let result else { return true }
        continuation.resume(with: result)
        return false
    }
}

/// An attempt at locking the scanner, which can be given up from any thread. Until the lock is sent, that cuts the
/// connection. Afterwards it only leaves a mark: the attempt has to hear the answer to be able to unlock.
final class Claim: Sendable {
    private struct State {
        var hasStarted = false
        var isLocking = false
        var isGivenUp = false
    }

    private let connection: NWConnection
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(_ connection: NWConnection) { self.connection = connection }

    var isGivenUp: Bool { state.withLock { $0.isGivenUp } }

    /// Start connecting; false if the claim has been given up. An `NWConnection` that is cancelled before it starts
    /// never tells its state handler, so whoever waited for that would wait for ever.
    func start(on queue: DispatchQueue) -> Bool {
        state.withLock {
            guard !$0.isGivenUp else { return false }
            $0.hasStarted = true
            connection.start(queue: queue)
            return true
        }
    }

    /// The last point at which giving up leaves nothing to undo.
    func willLock() throws {
        try state.withLock {
            guard !$0.isGivenUp else { throw CancellationError() }
            $0.isLocking = true
        }
    }

    func giveUp() {
        state.withLock {
            $0.isGivenUp = true
            if $0.hasStarted, !$0.isLocking { connection.cancel() }
        }
    }
}

/// Cancels a connection that takes too long. If that happens before the connection starts, its state handler may never
/// hear of it (see ``StartWait``), so this ends the wait for the start as well.
final class TimeLimit: Sendable {
    private struct State {
        var isOver = false
        var isStopped = false
        var wait: StartWait?
    }

    private let connection: NWConnection
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(_ connection: NWConnection, queue: DispatchQueue, after duration: Duration) {
        self.connection = connection
        queue.asyncAfter(deadline: .now() + duration.dispatchInterval) { [weak self] in self?.expire() }
    }

    var isOver: Bool { state.withLock { $0.isOver } }

    /// The work was done in time: leave the connection alone from now on.
    func stop() {
        state.withLock {
            $0.isStopped = true
            $0.wait = nil
        }
    }

    /// False, with `wait` ended, if the time is up already.
    func covers(_ wait: StartWait) -> Bool {
        let isOver = state.withLock {
            if !$0.isOver { $0.wait = wait }
            return $0.isOver
        }
        if isOver { wait.end(.failure(ScannerError.connectionClosed)) }
        return !isOver
    }

    func expire() {
        let (expires, wait) = state.withLock { state -> (Bool, StartWait?) in
            guard !state.isStopped, !state.isOver else { return (false, nil) }
            state.isOver = true
            defer { state.wait = nil }
            return (true, state.wait)
        }
        guard expires else { return }
        connection.cancel()
        wait?.end(.failure(ScannerError.connectionClosed))
    }
}

/// A flag that can be claimed once, from any thread.
final class OnceFlag: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: false)

    func claim() -> Bool {
        state.withLock { claimed in
            if claimed { return false }
            claimed = true
            return true
        }
    }

    var isClaimed: Bool { state.withLock { $0 } }
}

extension Duration {
    var dispatchInterval: DispatchTimeInterval {
        let milliseconds = Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15
        return .milliseconds(Int(max(0, min(milliseconds, Double(Int32.max)))))
    }
}

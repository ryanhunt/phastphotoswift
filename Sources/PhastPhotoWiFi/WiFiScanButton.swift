import Foundation
import Network
import os
import PhastPhotoProtocol

/// Listen for one FF-680W Start press over Wi-Fi. Listening checks the stored name.
/// Only explicit claim and restore calls change the scanner's registration.
public struct WiFiScanButton: Sendable {
    public let endpoint: NWEndpoint

    public let receiverName: String

    /// Pin a remembered scanner by its INFO serial number, including after DHCP changes.
    public let expectedSerialNumber: String?

    public init(endpoint: NWEndpoint, receiverName: String = WiFiScanButton.localReceiverName,
                expectedSerialNumber: String? = nil) {
        self.expectedSerialNumber = expectedSerialNumber
        self.receiverName = receiverName
        self.endpoint = endpoint
    }

    public enum Discovery: Sendable {
        /// Only unicast SNMP, UDP replies and TCP. No multicast entitlement needed.
        case unicastOnly
        /// Also join the scanner announcement group. Requires multicast permission on iOS.
        case multicastAndUnicast

        #if os(iOS)
        public static let platformDefault = Self.unicastOnly
        #else
        public static let platformDefault = Self.multicastAndUnicast
        #endif

        func makeGroup(_ create: () throws -> NWConnectionGroup) rethrows -> NWConnectionGroup? {
            self == .unicastOnly ? nil : try create()
        }
    }

    /// Wait for Start, run the caller's scan on the supplied transport, then stop listening.
    /// If multicast is filtered, also watch the FF-680W's UDP listener using read-only SNMP.
    /// Pass the previous onTransaction value for this scanner to speed up the next press.
    /// Without multicast this is an estimate, since several replies can be in flight at once.
    public func withStart<Result: Sendable>(discovery mode: Discovery = .platformDefault,
                                           lastTransaction: UInt16? = nil,
                                           onTransaction: @escaping @Sendable (UInt16) -> Void = { _ in },
                                           onReady: @Sendable () -> Void = {},
                                           scan: @escaping @Sendable (NetworkTransport) async throws -> Result) async throws -> Result {
        let queue = DispatchQueue(label: "PhastPhotoScanner.WiFiScanButton")
        let (scanner, local, interface) = try await addresses(queue: queue)
        let host = NWEndpoint.Host.ipv4(scanner)
        let name = receiverName
        try await Self.requireRegistration(host: "\(scanner)", name: name)
        if expectedSerialNumber != nil { try await verifyTarget(host: "\(scanner)") }
        if mode == .unicastOnly {
            let probe = SNMPClient(host: "\(scanner)", community: "public", timeout: .seconds(1))
            defer { Task { await probe.close() } }
            _ = try Self.portOpen(await probe.exchange(.getRequest, oids: [Self.eventPortOID]))
        }
        let port = NWEndpoint.Port(rawValue: EpsonPushScan.port)!
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(local), port: port)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel() }

        let state = OSAllocatedUnfairLock(initialState: DiscoveryState())
        let claimed = OnceFlag()

        let (connections, incoming) = AsyncThrowingStream<NWConnection, Error>.makeStream(bufferingPolicy: .bufferingOldest(4))
        let (announcements, announce) = AsyncThrowingStream<EpsonPushScan.Announcement, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { incoming.finish(); announce.finish() }
        listener.newConnectionHandler = { connection in
            guard Self.isPeer(connection.endpoint, scanner) else { connection.cancel(); return }
            Self.trace("received the scanner's TCP connection")
            switch incoming.yield(connection) {
            case .dropped(let dropped): dropped.cancel()
            case .terminated: connection.cancel()
            default: break
            }
        }
        let discovery = try mode.makeGroup {
            try Self.multicast(scanner: scanner, interface: interface, announce: announce,
                               report: { Self.trace($0) }) { id in
                state.withLock { $0.record(id, multicast: true) }
            }
        }
        defer { discovery?.cancel() }
        try await Self.start(listener, queue: queue, incoming: incoming)
        if let discovery {
            try await Self.start(discovery, queue: queue, announcements: announce)
        } else {
            announce.finish()
        }
        try Task.checkCancellation()

        let (starts, start) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let (ends, end) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
        defer { start.finish(); end.finish() }
        Self.trace("listening on \(interface.name), \(mode), TCP \(port.rawValue), paired name read")
        onReady()
        return try await withThrowingTaskGroup(of: Result?.self) { group in
            if mode == .multicastAndUnicast {
                group.addTask {
                    try await Self.advertise(announcements, host: host, port: port, local: local, name: name, queue: queue)
                    return nil
                }
            }
            group.addTask {
                try await Self.watchPort(required: mode == .unicastOnly, scanner: scanner, local: local, name: name, queue: queue,
                                         lastTransaction: lastTransaction, state: state, claimed: claimed)
                return nil
            }
            group.addTask {
                try await Self.serve(connections, queue: queue, start: start, end: end, announced: {
                    state.withLock { $0.recent }
                }) { job in
                    // Another app can claim Start between JobList and PushScan.
                    try await Self.requireRegistration(host: "\(scanner)", name: name)
                    if job == .writeJob {
                        _ = claimed.claim()
                    }
                    let transport = NetworkTransport(host: "\(scanner)", timeout: .seconds(3))
                    try await transport.perform(job)
                    if job == .writeJob, let id = state.withLock({ $0.transaction }) { onTransaction(id) }
                    Self.trace("\(job == .writeJob ? "JOBW" : "JOBR") acknowledged and unlocked")
                }
                return nil
            }
            group.addTask {
                for await _ in starts {
                    try Task.checkCancellation()
                    let result: Result
                    do {
                        let target = NWEndpoint.hostPort(host: host, port: NWEndpoint.Port(rawValue: ISPacket.port)!)
                        result = try await scan(NetworkTransport(startEndpoint: target, serial: expectedSerialNumber))
                    } catch {
                        if !Task.isCancelled { try? await Self.waitForEnd(ends) }
                        throw error
                    }
                    try await Self.waitForEnd(ends)
                    return result
                }
                return nil
            }
            defer { group.cancelAll() }
            // The optional SNMP watcher can finish independently of the two listeners.
            while let completed = try await group.next() {
                if let result = completed { return result }
                try Task.checkCancellation()
            }
            throw ScannerError.connectionClosed
        }
    }

    /// Check delivery independently of pairing, SOAP and acquisition. No discovery replies are sent.
    package func monitor(report: @escaping @Sendable (String) -> Void) async throws {
        let queue = DispatchQueue(label: "PhastPhotoScanner.WiFiScanButton.monitor")
        let (scanner, _, interface) = try await addresses(queue: queue)
        let (stream, announce) = AsyncThrowingStream<EpsonPushScan.Announcement, Error>.makeStream()
        let discovery = try Self.multicast(scanner: scanner, interface: interface, announce: announce, report: report) { _ in }
        defer { discovery.cancel(); announce.finish() }
        try await Self.start(discovery, queue: queue, announcements: announce)
        report("listening on \(interface.name) for NetScan multicast, UDP \(EpsonPushScan.port) (passive)")
        var accepted = 0
        for try await _ in stream {
            accepted += 1
            report("accepted scanner announcement #\(accepted)")
        }
        report("received \(accepted) valid scanner announcements")
    }

    private static func multicast(scanner: IPv4Address, interface: NWInterface,
                                  announce: AsyncThrowingStream<EpsonPushScan.Announcement, Error>.Continuation,
                                  report: @escaping @Sendable (String) -> Void,
                                  onAnnouncement: @escaping @Sendable (UInt16) -> Void) throws -> NWConnectionGroup {
        let port = NWEndpoint.Port(rawValue: EpsonPushScan.port)!
        let multicast = try NWMulticastGroup(for: [.hostPort(host: NWEndpoint.Host(EpsonPushScan.multicastAddress), port: port)])
        let udp = NWParameters.udp
        udp.requiredInterface = interface
        udp.allowLocalEndpointReuse = true  // Allow a passive multicast observer on the same group.
        let discovery = NWConnectionGroup(with: multicast, using: udp)
        let counts = OSAllocatedUnfairLock(initialState: (received: 0, rejected: 0))
        discovery.setReceiveHandler(maximumMessageSize: 65_535, rejectOversizedMessages: false) { message, data, complete in
            let received = counts.withLock { $0.received += 1; return $0.received }
            let fromScanner = message.remoteEndpoint.map { Self.isPeer($0, scanner) } ?? false
            report("UDP #\(received), \(data?.count ?? 0) bytes, scanner peer: \(fromScanner)")
            guard fromScanner, complete, let data, data.count <= 1024,
                  let packet = EpsonPushScan.Announcement(data) else {
                let rejected = counts.withLock { $0.rejected += 1; return $0.rejected }
                report("rejected UDP frame (\(rejected) of \(received))")
                return
            }
            onAnnouncement(packet.transactionID)
            announce.yield(packet)
        }
        return discovery
    }

    /// A missing ScanEnd must not lose an already saved batch or leave the listener open.
    static func waitForEnd(_ ends: AsyncStream<Void>, timeout: Duration = .seconds(5)) async throws {
        let received = await withTaskGroup(of: Bool.self) { done in
            done.addTask { for await _ in ends { return true }; return false }
            done.addTask { try? await Task.sleep(for: timeout); return false }
            defer { done.cancelAll() }
            return await done.next() ?? false
        }
        try Task.checkCancellation()
        if !received { trace("finished without ScanEnd") }
    }

    private func addresses(queue: DispatchQueue) async throws -> (IPv4Address, IPv4Address, NWInterface) {
        let timeout: Duration = .seconds(5)
        let connection = NWConnection(to: endpoint, using: NetworkTransport.parameters(for: endpoint, timeout: timeout))
        defer { connection.cancel() }
        try await Self.bounded(connection, queue: queue, timeout: timeout) {
            try await NetworkTransport.start(connection, queue: queue)
        }
        guard let path = connection.currentPath,
              case .hostPort(.ipv4(let peer), _) = path.remoteEndpoint,
              case .hostPort(.ipv4(let local), _) = path.localEndpoint,
              let interface = Self.interface(for: local, on: path) else {
            throw ScannerError.connectionFailed("Wi-Fi Start requires an IPv4 route to the scanner.")
        }
        // Network.framework may attach a scope to an IPv4 address. Never put %en0 in a wire field.
        return (IPv4Address(peer.rawValue)!, IPv4Address(local.rawValue)!, interface)
    }

    /// Two interfaces may have the same type. Match the address chosen for this scanner.
    private static func interface(for local: IPv4Address, on path: NWPath) -> NWInterface? {
        if let interface = local.interface { return interface }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(first) }
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == AF_INET else { continue }
            var ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            if withUnsafeBytes(of: &ip, { local.rawValue.elementsEqual($0) }) {
                let name = String(cString: entry.pointee.ifa_name)
                return path.availableInterfaces.first { $0.name == name }
            }
        }
        return nil
    }

    private static func isPeer(_ endpoint: NWEndpoint, _ address: IPv4Address) -> Bool {
        if case .hostPort(.ipv4(let peer), _) = endpoint { return peer.rawValue == address.rawValue }
        return false
    }

    private static func trace(_ message: @autoclosure () -> String) {
        if ProcessInfo.processInfo.environment["PHASTPHOTO_WIFI_START_TRACE"] != nil {
            print("Wi-Fi Start: \(message())")
        }
    }

    struct DiscoveryState: Sendable {
        private(set) var transaction: UInt16?
        private var last: ContinuousClock.Instant?
        private var multicast = false

        var recent: Bool { last.map { $0.duration(to: .now) < .seconds(30) } ?? false }
        var hasMulticast: Bool { multicast && recent }

        mutating func record(_ id: UInt16, multicast: Bool) {
            self.multicast = multicast
            transaction = id
            last = .now
        }

        /// A delayed real announcement always wins over an inferred number.
        mutating func offer(_ id: UInt16) -> Bool {
            guard !hasMulticast else { return false }
            record(id, multicast: false)
            return true
        }
    }

    /// MIB-II udpLocalPort for 0.0.0.0:2968. The FF-680W opens this socket only
    /// during destination discovery. A missing row is the normal idle response.
    static let eventPortOID: SNMPOID = "1.3.6.1.2.1.7.5.1.2.0.0.0.0.2968"

    static func isDiscovering(_ pdu: SNMPPDU) -> Bool {
        guard pdu.kind == .getResponse, pdu.errorStatus == 0, pdu.errorIndex == 0,
              pdu.bindings.count == 1, let binding = pdu.bindings.first,
              binding.oid == eventPortOID, case .integer(let port) = binding.value else { return false }
        return port == EpsonPushScan.port
    }

    /// Try the expected next press first. The last offer can be ahead of the accepted
    /// reply, so overlap the previous window before allowing for missed presses.
    static func transactions(after last: UInt16?, startingAt first: UInt16 = 1) -> [UInt16] {
        var ids: [UInt16] = []
        if let last {
            ids.append(last &+ 1)
            for offset in UInt16(0)...6 { ids.append(last &- offset) }
            for offset in UInt16(2)...8 { ids.append(last &+ offset) }
        }
        for offset in 0..<DiscoveryWindow.width {
            let id = first &+ offset
            if !ids.contains(id) { ids.append(id) }
        }
        return ids
    }

    /// Send at most one window for each opening of the scanner's port. If a cold
    /// receiver ran through every candidate, a later press can recover a higher ID.
    struct DiscoveryWindow {
        static let width: UInt16 = 32
        private var first: UInt16 = 1
        private(set) var answered = false

        mutating func closed() { answered = false }

        mutating func begin(after hint: UInt16?) -> [UInt16] {
            guard !answered else { return [] }
            answered = true
            return transactions(after: hint, startingAt: first)
        }

        mutating func exhausted() { first &+= Self.width }
    }

    static func portOpen(_ pdu: SNMPPDU) throws -> Bool {
        if isDiscovering(pdu) { return true }
        guard pdu.kind == .getResponse, pdu.errorStatus == SNMPPDU.noSuchName else {
            throw ScannerError.connectionFailed("Unexpected Wi-Fi Start SNMP response.")
        }
        return false
    }

    private static func watchPort(required: Bool, scanner: IPv4Address, local: IPv4Address, name: String, queue: DispatchQueue,
                                  lastTransaction: UInt16?, state: OSAllocatedUnfairLock<DiscoveryState>,
                                  claimed: OnceFlag) async throws {
        let client = SNMPClient(host: "\(scanner)", port: SNMP.port, community: "public", timeout: .milliseconds(500))
        defer { Task { await client.close() } }
        func open() async throws -> Bool {
            let pdu = try await client.exchange(.getRequest, oids: [eventPortOID])
            return try portOpen(pdu)
        }
        var window = DiscoveryWindow()
        while !claimed.isClaimed && !Task.isCancelled {
            do {
                try await Task.sleep(for: .milliseconds(300))
                guard !claimed.isClaimed else { break }
                guard try await open() else { window.closed(); continue }
                guard !window.answered, !state.withLock({ $0.hasMulticast }) else { continue }
                // Give a concurrently arriving multicast priority.
                try await Task.sleep(for: .milliseconds(80))
                guard !claimed.isClaimed, !state.withLock({ $0.hasMulticast }), try await open() else { continue }
                trace("scanner opened UDP 2968 without multicast, responding directly")
                let parameters = NWParameters.udp
                parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(local), port: .any)
                let connection = NWConnection(host: .ipv4(scanner), port: NWEndpoint.Port(rawValue: EpsonPushScan.port)!,
                                              using: parameters)
                defer { connection.cancel() }
                try await bounded(connection, queue: queue, timeout: .seconds(4)) {
                    try await NetworkTransport.start(connection, queue: queue)
                    let ids = window.begin(after: lastTransaction)
                    for (index, id) in ids.enumerated() {
                        try Task.checkCancellation()
                        guard !claimed.isClaimed, try await open(), !claimed.isClaimed,
                              state.withLock({ $0.offer(id) }) else { return }
                        try Task.checkCancellation()
                        let offer = EpsonPushScan.Announcement(transactionID: id)
                        guard let reply = offer.reply(clientName: name, address: "\(local)") else { return }
                        try await send(reply, over: connection)
                        // Give a likely match time to close the port before sending another offer.
                        try await Task.sleep(for: .milliseconds(lastTransaction != nil && index < 3 ? 120 : 25))
                    }
                    window.exhausted()
                }
            } catch ScannerError.timedOut {
                if required && !claimed.isClaimed { throw ScannerError.timedOut }
                trace("SNMP timeout, continuing to watch for Start")
            } catch {
                if required && !claimed.isClaimed { throw error }
                if !Task.isCancelled { trace("SNMP fallback stopped: \(error.localizedDescription)") }
                break
            }
        }
    }

    private static func advertise(_ announcements: AsyncThrowingStream<EpsonPushScan.Announcement, Error>,
                                  host: NWEndpoint.Host, port: NWEndpoint.Port, local: IPv4Address, name: String,
                                  queue: DispatchQueue) async throws {
        let clock = ContinuousClock()
        var previous: (id: UInt16, time: ContinuousClock.Instant)?
        for try await packet in announcements {
            let now = clock.now
            if let previous, previous.id == packet.transactionID, previous.time.duration(to: now) < .seconds(30) { continue }
            previous = (packet.transactionID, now)
            guard let reply = packet.reply(clientName: name, address: "\(local)") else {
                throw ScannerError.connectionFailed("The paired destination name is too long.")
            }
            trace("answering announcement \(packet.transactionID) with \(packet.tags.joined(separator: ", "))")
            let parameters = NWParameters.udp
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(local), port: .any)
            let connection = NWConnection(host: host, port: port, using: parameters)
            defer { connection.cancel() }
            try await bounded(connection, queue: queue, timeout: .seconds(5)) {
                try await NetworkTransport.start(connection, queue: queue)
                try await sendBurst { try await send(reply, over: connection) }
            }
        }
    }

    /// A connected UDP socket can report a refusal on a later send after the
    /// scanner has already switched to TCP. A redundant reply must not cancel that job.
    static func sendBurst(interval: Duration = .milliseconds(500), sendReply: () async throws -> Void) async throws {
        for index in 0..<3 {
            if index > 0 { try await Task.sleep(for: interval) }
            try Task.checkCancellation()
            do {
                try await sendReply()
                trace("sent UDP reply \(index + 1)")
            } catch NWError.posix(.ECONNREFUSED) where index > 0 {
                trace("scanner refused UDP retry \(index + 1), keeping TCP listener active")
                return
            }
        }
    }

    static func serve(_ connections: AsyncThrowingStream<NWConnection, Error>,
                      queue: DispatchQueue, start: AsyncStream<Void>.Continuation, end: AsyncStream<Void>.Continuation,
                      announced: () -> Bool, exchangeJob: (FF680WJobControl) async throws -> Void) async throws {
        let clock = ContinuousClock()
        var prepared: ContinuousClock.Instant?
        var triggered = false
        for try await connection in connections {
            try Task.checkCancellation()
            var answered = false
            defer { if !answered { connection.cancel() } }
            let headers: EpsonPushScan.Headers
            let request: EpsonPushScan.Request
            do {
                let message = try await bounded(connection, queue: queue, timeout: .seconds(4)) {
                    try await NetworkTransport.start(connection, queue: queue)
                    return try await readRequest(connection)
                }
                guard let parsed = EpsonPushScan.Request(body: message.body), parsed.product == EpsonPushScan.pid else {
                    trace("request did not contain an FF-680W job")
                    continue
                }
                (headers, request) = (message.headers, parsed)
                trace("received \(parsed.kind.rawValue)")
            } catch {
                try Task.checkCancellation()
                trace("could not read the scanner's request: \(error.localizedDescription)")
                continue
            }
            var ok = true
            var jobError: (any Error)?
            var beginScan = false
            do {
                if let time = prepared, time.duration(to: clock.now) >= .seconds(15) { prepared = nil }
                switch request.kind {
                case .jobList where !triggered && prepared == nil && announced():
                    try await exchangeJob(.writeJob)
                case .push where !triggered && prepared != nil && request.jobNumber == 0:
                    prepared = nil
                    try await exchangeJob(.readJob)
                    beginScan = true
                case .end where triggered:
                    break
                default:
                    ok = false
                }
            } catch {
                jobError = error
                ok = false
            }
            try Task.checkCancellation()
            let response = headers.response(to: request, ok: ok)
            try await bounded(connection, queue: queue, timeout: .seconds(4)) {
                try await send(response, over: connection)
            }
            // The scanner closes first. Do not block the next callback or acquisition on FIN.
            queue.asyncAfter(deadline: .now() + 2) { connection.cancel() }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in
                connection.cancel()
            }
            answered = true
            trace("answered \(request.kind.rawValue) with \(ok ? "OK" : "ERROR")")
            if let jobError { throw jobError }
            if ok, request.kind == .jobList { prepared = clock.now }
            if beginScan {
                triggered = true
                start.yield(())
            }
            if triggered, request.kind == .end { end.yield(()) }
        }
    }

    private static func readRequest(_ connection: NWConnection) async throws -> (headers: EpsonPushScan.Headers, body: Data) {
        var bytes = Data()
        while bytes.count < EpsonPushScan.Headers.limit + EpsonPushScan.Headers.separator.count {
            let chunk: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { data, _, _, error in
                    if let error { continuation.resume(throwing: error) }
                    else if let data, !data.isEmpty { continuation.resume(returning: data) }
                    else { continuation.resume(throwing: ScannerError.connectionClosed) }
                }
            }
            bytes.append(chunk)
            if let separator = bytes.range(of: EpsonPushScan.Headers.separator) {
                guard separator.lowerBound <= EpsonPushScan.Headers.limit,
                      let headers = EpsonPushScan.Headers(Data(bytes[..<separator.lowerBound])) else { break }
                var body = Data(bytes[separator.upperBound...])
                if body.count < headers.length {
                    let rest = try await NetworkTransport.receive(exactly: headers.length - body.count, from: connection)
                    body.append(rest)
                }
                guard body.count == headers.length else { break }
                return (headers, body)
            }
        }
        throw ScannerError.connectionFailed("The scanner sent an invalid Wi-Fi Start request.")
    }

    private static func send(_ data: Data, over connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    private static func bounded<T>(_ connection: NWConnection, queue: DispatchQueue, timeout: Duration,
                                   operation: () async throws -> T) async throws -> T {
        let timer = DispatchWorkItem { connection.cancel() }
        queue.asyncAfter(deadline: .now() + timeout.dispatchInterval, execute: timer)
        defer { timer.cancel() }
        return try await withTaskCancellationHandler(operation: operation, onCancel: { connection.cancel() })
    }

    static func start(_ listener: NWListener, queue: DispatchQueue,
                      incoming: AsyncThrowingStream<NWConnection, Error>.Continuation) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, Error>) in
                let once = OnceFlag()
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if once.claim() { ready.resume() }
                    case .waiting(let error), .failed(let error):
                        if once.claim() { ready.resume(throwing: error) }
                        incoming.finish(throwing: error)
                    case .cancelled:
                        if once.claim() { ready.resume(throwing: CancellationError()) }
                        incoming.finish()
                    default: break
                    }
                }
                listener.start(queue: queue)
            }
        } onCancel: { listener.cancel() }
    }

    private static func start(_ discovery: NWConnectionGroup, queue: DispatchQueue,
                              announcements: AsyncThrowingStream<EpsonPushScan.Announcement, Error>.Continuation) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, Error>) in
                let once = OnceFlag()
                discovery.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if once.claim() { ready.resume() }
                    case .waiting(let error), .failed(let error):
                        if once.claim() { ready.resume(throwing: error) }
                        announcements.finish(throwing: error)
                    case .cancelled:
                        if once.claim() { ready.resume(throwing: CancellationError()) }
                        announcements.finish()
                    default: break
                    }
                }
                discovery.start(queue: queue)
            }
        } onCancel: { discovery.cancel() }
    }
}

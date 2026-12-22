import Foundation
import Network
import os
import PhastPhotoProtocol
import PhastPhotoTesting
import Testing
@testable import PhastPhotoWiFi

/// A loopback "IS" server in front of a ``SimulatedScanner``: hello, lock, `0x2000` data, unlock.
final class ISTestServer: Sendable {
    let scanner: SimulatedScanner
    /// Hello payload; a busy scanner names its holder here and resets the connection on lock.
    let hello: Data
    let refusesLock: Bool
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ISTestServer")
    private let received = OSAllocatedUnfairLock<[ISPacket]>(initialState: [])
    private let jobReply: (@Sendable (ISPacket) async -> ISPacket)?
    private let unlockReply: ISPacket
    private let lockReply: (@Sendable () async -> ISPacket?)?
    private let sendsHello: Bool
    private let connections = OSAllocatedUnfairLock(initialState: 0)

    init(scanner: SimulatedScanner, hello: Data = Data([0x01, 0x04, 0x00, 0x00, 0x00]), refusesLock: Bool = false,
         unlockReply: ISPacket = ISPacket(type: ISPacketType.unlock.reply), sendsHello: Bool = true,
         jobReply: (@Sendable (ISPacket) async -> ISPacket)? = nil,
         lockReply: (@Sendable () async -> ISPacket?)? = nil) throws {
        self.jobReply = jobReply
        self.lockReply = lockReply
        self.sendsHello = sendsHello
        self.unlockReply = unlockReply
        self.scanner = scanner
        self.hello = hello
        self.refusesLock = refusesLock
        listener = try NWListener(using: .tcp, on: .any)
    }

    /// Packet types received from clients, in order.
    var packets: [ISPacket] { received.withLock { $0 } }
    var packetTypes: [ISPacketType] { packets.map(\.type) }
    var connectionCount: Int { connections.withLock { $0 } }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [self, hello] conn in
            connections.withLock { $0 += 1 }
            conn.start(queue: queue)
            // The hello goes out from the listener's queue, as a scanner sends it at once: a Task would wait for
            // a free cooperative thread, which on a busy CI runner took longer than the probe's 300 ms read window.
            if sendsHello { conn.send(content: ISPacket(type: .hello, payload: hello).encoded, completion: .idempotent) }
            Task { await self.serve(conn) }
        }
        return try await withCheckedThrowingContinuation { continuation in
            let once = OnceFlag()
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: if once.claim() { continuation.resume(returning: listener.port!.rawValue) }
                case .failed(let error): if once.claim() { continuation.resume(throwing: error) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }

    /// Stops and returns once the listener has let go of its port, so a test can use the port as one nothing
    /// listens on without sleeping and hoping.
    func stopAndWait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { state in
                if case .cancelled = state { continuation.resume() }
            }
            listener.cancel()
        }
    }

    private func serve(_ conn: NWConnection) async {
        defer { conn.cancel() }
        do {
            while true {
                let packet = try await NetworkTransport.receivePacket(conn)
                received.withLock { $0.append(packet) }
                switch packet.type {
                case .lock:
                    if refusesLock { return }
                    if let lockReply {
                        guard let reply = await lockReply() else { return }
                        try await NetworkTransport.send(reply, on: conn)
                        continue
                    }
                    try await NetworkTransport.send(ISPacket(type: ISPacketType.lock.reply, payload: Data([0x06])), on: conn)
                case .unlock:
                    await scanner.markClosed()
                    try await NetworkTransport.send(unlockReply, on: conn)
                    return
                case FF680WJobControl.writeJob.request.type:
                    guard let jobReply else { return }
                    let bytes = await jobReply(packet).encoded
                    for part in [bytes.prefix(3), bytes.dropFirst(3).prefix(10), bytes.dropFirst(13)] where !part.isEmpty {
                        try await withCheckedThrowingContinuation { (sent: CheckedContinuation<Void, Error>) in
                            conn.send(content: part, completion: .contentProcessed { error in
                                if let error { sent.resume(throwing: error) } else { sent.resume() }
                            })
                        }
                    }
                case .data:
                    guard let request = packet.dataRequest else { return }
                    let reply = try await scanner.handle(request.escI, replyLength: request.replyLength)
                    try await NetworkTransport.send(ISPacket(type: ISPacketType.data.reply, payload: reply), on: conn)
                default:
                    return
                }
            }
        } catch {
            return
        }
    }
}

@Suite(.timeLimit(.minutes(1)), .loopbackSockets) struct NetworkTransportTests {
    @Test(arguments: ScanSettings.Profile.allCases)
    func scanProfilesSurviveBlockSizeRetry(_ profile: ScanSettings.Profile) async throws {
        let scanner = SimulatedScanner()
        await scanner.configure { $0.acceptsBlockSize = false }
        let server = try ISTestServer(scanner: scanner)
        let port = try await server.start()
        defer { server.stop() }
        var settings = ScanSettings(profile: profile)
        settings.cropMargin = 5
        settings.colorMode = .blue
        settings.gamma = .linear
        let transport = NetworkTransport(host: "127.0.0.1", port: port, timeout: patience)
        try await ScannerSession.withSession(transport: transport) { session in
            try await session.scan(settings) { _ in }
        }
        #expect(await scanner.parameterBlocks == [settings.parameterBlock(), settings.parameterBlock(includingBlockSize: false)])
    }

    @Test func sessionOverLoopback() async throws {
        let scanner = SimulatedScanner()
        await scanner.configure {
            $0.imageReplies = ScannerSessionTests.onePrintDuplex(fakeScanJPEG(filler: 200_000), fakeScanJPEG())
        }
        let server = try ISTestServer(scanner: scanner)
        let port = try await server.start()
        defer { server.stop() }

        let transport = NetworkTransport(host: "127.0.0.1", port: port, timeout: .seconds(10))
        let log = PageLog()
        try await ScannerSession.withSession(transport: transport) { session async throws in
            #expect(try await session.info().productName == "FF-680W")
            try await session.scan(ScanSettings()) { log.append($0) }
        }
        #expect(log.all.map(\.height) == [1263, 1200])
        #expect(log.all.first?.jpeg.count == fakeScanJPEG(filler: 200_000).count)
        #expect(await transport.hello?.holderAddress == nil)
        #expect(server.packetTypes.first == .lock)
        #expect(server.packetTypes.last == .unlock)
        #expect(await scanner.closed)
    }

    @Test func busyScannerNamesHolder() async throws {
        // busy hello: 01 04 81 00 01 01 01, address length 4, 192.0.2.7
        let busy = Data([0x01, 0x04, 0x81, 0x00, 0x01, 0x01, 0x01, 0x04, 192, 0, 2, 7])
        let server = try ISTestServer(scanner: SimulatedScanner(), hello: busy, refusesLock: true)
        let port = try await server.start()
        defer { server.stop() }

        let session = ScannerSession(transport: NetworkTransport(host: "127.0.0.1", port: port, timeout: .seconds(10)))
        await #expect {
            try await session.open()
        } throws: { error in
            guard case ScannerError.busy(let holder) = error else { return false }
            return holder == "192.0.2.7"
        }
    }

    /// What a scanner can do with the lock, and what each hello makes of it.
    enum LockAnswer: String, CaseIterable, Sendable {
        case none, refusal, hangUp, wrongType, wrongPayload, empty, oversized

        /// The error after a hello that said the scanner was free. Only a scanner that turned the lock down is in use:
        /// a silent one was reported as busy too, and people went looking for the other client.
        var errorWhenFree: String {
            switch self {
            case .none: "timedOut"
            case .refusal, .hangUp: "busy(holder: nil)"
            case .wrongType: "unexpectedPacket(type: 40960)"
            case .wrongPayload, .empty: #"connectionFailed("The scanner sent an invalid reply to the lock.")"#
            case .oversized: #"connectionFailed("The scanner sent an oversized IS reply.")"#
            }
        }

        var packet: ISPacket? {
            switch self {
            case .none, .hangUp: nil
            case .refusal: ISPacket(type: ISPacketType.lock.reply, payload: Data([0x15]))
            case .wrongType: ISPacket(type: ISPacketType.data.reply, payload: Data([ESCI2.acknowledge]))
            case .wrongPayload: ISPacket(type: ISPacketType.lock.reply, payload: Data([0x42]))
            case .empty: ISPacket(type: ISPacketType.lock.reply)
            case .oversized: ISPacket(type: ISPacketType.lock.reply, payload: Data([ESCI2.acknowledge, 0]))
            }
        }
    }

    @Test(arguments: LockAnswer.allCases, [false, true])
    func onlyARefusedLockMeansBusy(answer: LockAnswer, busyHello: Bool) async throws {
        let (gate, release) = AsyncStream<Void>.makeStream()
        let answered = OSAllocatedUnfairLock(initialState: false)
        let server = try ISTestServer(
            scanner: SimulatedScanner(),
            hello: busyHello ? Data([1, 4, 0x81, 0, 1, 1, 1, 4, 192, 0, 2, 7]) : Data([1, 4, 0, 0, 0]),
            lockReply: {
                if answered.withLock({ defer { $0 = true }; return $0 }) {
                    return ISPacket(type: ISPacketType.lock.reply, payload: Data([ESCI2.acknowledge]))
                }
                if answer == .none { for await _ in gate { break } }
                return answer.packet
            })
        let port = try await server.start()
        defer { release.finish(); server.stop() }
        let transport = NetworkTransport(host: "127.0.0.1", port: port, timeout: answer == .none ? .seconds(2) : patience)
        do {
            try await transport.open()
            Issue.record("opened")
        } catch {
            #expect(String(describing: error) == (busyHello ? #"busy(holder: Optional("192.0.2.7"))"# : answer.errorWhenFree))
            #expect(!error.localizedDescription.contains("192.0.2.7"))  // kept for the app, not for its messages
        }
        #expect(server.packetTypes == [.lock])
        try await transport.open()  // nothing left over from the failed attempt
        await transport.close()
        #expect(server.packetTypes == [.lock, .lock, .unlock])
    }

    /// The ways a connection ends under the lock. The scanner hanging up is a refusal; this end's network failing isn't.
    @Test func lockFailureTellsHangingUpFromOtherErrors() {
        let free = ScannerHello(payload: Data([1, 4, 0, 0, 0]))
        func outcome(_ error: Error) -> String { NetworkTransport.lockFailure(.failure(error), hello: free).map { String(describing: $0) } ?? "locked" }
        for error in [ScannerError.connectionClosed, NWError.posix(.ECONNRESET), NWError.posix(.EPIPE), NWError.posix(.ENOTCONN),
                      NWError.posix(.ECONNABORTED)] as [Error] {
            #expect(outcome(error) == "busy(holder: nil)", "\(error)")
        }
        #expect(outcome(ScannerError.timedOut) == "timedOut")
        for error in [NWError.posix(.ENETDOWN), .posix(.EHOSTUNREACH), .posix(.ETIMEDOUT)] {
            #expect(outcome(error) == String(describing: error))  // `claim` makes it a failed connection
        }
        #expect(outcome(ProtocolError.badPacketHeader(Data([1, 2, 3])))
                == #"connectionFailed("The scanner sent an invalid reply to the lock.")"#)
    }

    @Test func connectionRefused() async throws {
        // bind and release a port so nothing listens on it
        let server = try ISTestServer(scanner: SimulatedScanner())
        let port = try await server.start()
        await server.stopAndWait()

        let transport = NetworkTransport(host: "127.0.0.1", port: port, timeout: .seconds(5))
        await #expect(throws: ScannerError.self) { try await transport.open() }
    }

    /// A connection reset before the hello is a failed connection, not a raw `NWError`. (The iOS 26 simulator on
    /// a CI runner turned the refused connect above into exactly this: connected, then reset.)
    @Test func resetBeforeTheHelloIsAConnectionFailure() async throws {
        let server = try ResettingServer()
        let transport = NetworkTransport(host: "127.0.0.1", port: server.port, timeout: .seconds(5))
        await #expect {
            try await transport.open()
        } throws: { error in
            guard case ScannerError.connectionFailed = error else { return false }
            return true
        }
        server.close()
    }

    /// The test server's hello must not wait for a cooperative thread. Under
    /// `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` (one cooperative thread, which this test blocks) a hello that waits
    /// for one never arrives, so this fails. The 30 s limit is only a backstop (a passing run returns at once):
    /// 300 ms and then 5 s were too short for the iOS Simulator on a busy CI runner.
    @Test func testServerSendsTheHelloWithoutACooperativeThread() async throws {
        let server = try ISTestServer(scanner: SimulatedScanner())
        let port = try await server.start()
        defer { server.stop() }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { Darwin.close(fd) }
        var address = loopback(port: port)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        #expect(connected == 0)
        var timeout = timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var header = [UInt8](repeating: 0, count: ISPacket.headerLength)
        let n = recv(fd, &header, header.count, MSG_WAITALL)  // blocks this cooperative thread
        #expect(n == header.count && SubnetProbe.isHello(header), "no hello within 30 s (got \(n) bytes)")
    }
}

private func loopback(port: UInt16) -> sockaddr_in {
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    inet_pton(AF_INET, "127.0.0.1", &address.sin_addr)
    return address
}

/// Accepts one connection on a loopback port and resets it at once (`SO_LINGER` 0, then close).
private final class ResettingServer: Sendable {
    let port: UInt16
    private let fd: Int32

    init() throws {
        let listening = socket(AF_INET, SOCK_STREAM, 0)
        var address = loopback(port: 0)
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listening, $0, size) } }
        guard bound == 0, listen(listening, 4) == 0 else { Darwin.close(listening); throw POSIXError(.EADDRINUSE) }
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listening, $0, &size) } }
        fd = listening
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread {
            let client = accept(listening, nil, nil)
            guard client >= 0 else { return }
            var linger = Darwin.linger(l_onoff: 1, l_linger: 0)
            setsockopt(client, SOL_SOCKET, SO_LINGER, &linger, socklen_t(MemoryLayout<Darwin.linger>.size))
            Darwin.close(client)
        }
    }

    func close() { Darwin.close(fd) }
}

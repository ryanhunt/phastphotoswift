import Foundation
import Network
import PhastPhotoProtocol
import PhastPhotoTesting
import Testing
@testable import PhastPhotoWiFi

/// A ``SimulatedScanner`` behind a transport that stops at chosen points until the test lets it go on, so the test
/// decides which of two calls is where. ``events`` is everything that reached the transport, in order: `open`,
/// `FS X`, `FS Z`, each command, `<command> body` for each read of its body, and `close`.
///
/// `open` finishes even for a cancelled task, the harder case for the session: it then has a claim to release.
actor GatedTransport: ScannerTransport {
    nonisolated let pollInterval: Duration = .milliseconds(1)
    nonisolated let maintenanceModeDelay: Duration? = .zero
    let scanner = SimulatedScanner()
    private(set) var events: [String] = []
    /// Answer `FS X` with a NAK.
    private var refusesCommandMode = false
    private var command = ""
    private var gates: Set<String> = []
    private var held: [String: [CheckedContinuation<Void, Never>]] = [:]

    func hold(_ point: String) { gates.insert(point) }
    func isHeld(_ point: String) -> Bool { held[point] != nil }
    func letGo(_ point: String) {
        gates.remove(point)
        for waiting in held.removeValue(forKey: point) ?? [] { waiting.resume() }
    }
    func refuseCommandMode(_ refuses: Bool = true) { refusesCommandMode = refuses }
    func count(_ event: String) -> Int { events.filter { $0 == event }.count }

    private func pass(_ point: String) async {
        events.append(point)
        guard gates.contains(point) else { return }
        await withCheckedContinuation { held[point, default: []].append($0) }
    }

    func open() async throws { await pass("open") }

    func transfer(_ chunks: [Data], replyLength: Int) async throws -> Data {
        let data = chunks.reduce(into: Data()) { $0.append($1) }
        if data == ESCI2.enterCommandMode {
            await pass("FS X")
            if refusesCommandMode { return Data([0x15]) }
        } else if data == ESCI2.enterMaintenanceMode {
            await pass("FS Z")
        } else if data.isEmpty {
            await pass("\(command) body")
        } else {
            command = String(decoding: data.prefix(4), as: UTF8.self)
            await pass(command)
        }
        return try await scanner.handle(data, replyLength: replyLength)
    }

    func close() async {
        await pass("close")
        await scanner.markClosed()
    }
}

/// A call running in its own task, and how it ended ("ok", or the error) once it has. Waiting for ``ended()`` gives up
/// after ``patience``, so a call that never returns fails its test instead of hanging the run.
private final class Call: Sendable {
    private let log: EventLog<String>
    private let task: Task<Void, Never>

    init(_ body: @escaping @Sendable () async throws -> Void) {
        let log = EventLog<String>()
        self.log = log
        task = Task {
            do {
                try await body()
                log.append("ok")
            } catch {
                log.append(String(describing: error))
            }
        }
    }

    var outcome: String? { log.all.first }
    func cancel() { task.cancel() }
    func ended() async throws -> String {
        _ = try await eventually { outcome != nil }
        return outcome ?? "still running"
    }
}

private let cancelled = String(describing: CancellationError())

@Suite(.timeLimit(.minutes(2))) struct SessionLifecycleTests {
    /// Where an `open()` can be when something else happens, with what the transport has seen once an attempt given up
    /// there has let go: `FIN ` only if the scanner had entered command mode, and one `close`.
    static let setupPoints: [(point: String, released: [String])] = [
        ("open", ["open", "close"]),
        ("FS X", ["open", "FS X", "FIN ", "close"]),
        ("INFO", ["open", "FS X", "INFO", "INFO body", "FIN ", "close"]),
        ("INFO body", ["open", "FS X", "INFO", "INFO body", "FIN ", "close"]),
    ]
    static let opened = ["open", "FS X", "INFO", "INFO body"]

    /// Starts `count` overlapping opens, held at `point`.
    private func overlappingOpens(
        _ count: Int, of session: ScannerSession, on transport: GatedTransport, heldAt point: String
    ) async throws -> [Call] {
        await transport.hold(point)
        var calls: [Call] = []
        for number in 1 ... count {
            calls.append(Call { try await session.open() })
            // One at a time, so the first call is the one that started the attempt.
            try #require(try await eventually { await session.openCallers == number })
        }
        try #require(try await eventually { await transport.isHeld(point) })
        return calls
    }

    /// The session opens, answers and closes again after whatever the test did to it.
    private func checkReuse(of session: ScannerSession, on transport: GatedTransport) async throws {
        let before = await transport.events.count
        let reopened = Call {
            try await session.open()
            _ = try await session.status()
            await session.close()
        }
        #expect(try await reopened.ended() == "ok")
        #expect(await Array(transport.events.dropFirst(before)) == Self.opened + ["STAT", "FIN ", "close"])
    }

    // MARK: - Opening

    /// Two overlapping opens over the production transport failed every time: the second found a connection that was
    /// still being claimed, took it for an open one and sent its own `FS X` into the first one's handshake.
    @Test(.loopbackSockets) func overlappingOpensOverWiFiShareOneLock() async throws {
        var outcomes: [String] = []
        for _ in 0 ..< 30 {
            let scanner = SimulatedScanner()
            let server = try ISTestServer(scanner: scanner)
            let port = try await server.start()
            defer { server.stop() }
            let session = ScannerSession(transport: NetworkTransport(host: "127.0.0.1", port: port, timeout: patience))
            let calls = [Call { try await session.open() }, Call { try await session.open() }]
            for call in calls { outcomes.append(try await call.ended()) }
            let query = Call { _ = try await session.status() }
            outcomes.append(try await query.ended())
            await session.close()
            #expect(server.packetTypes.filter { $0 == .lock }.count == 1)
            #expect(server.packetTypes.filter { $0 == .unlock }.count == 1)
            #expect(await scanner.commands == ["INFO", "STAT", "FIN "])
        }
        #expect(outcomes == Array(repeating: "ok", count: 90))
    }

    @Test(arguments: setupPoints.map(\.point)) func overlappingOpensShareOneAttempt(point: String) async throws {
        let transport = GatedTransport()
        let session = ScannerSession(transport: transport)
        let calls = try await overlappingOpens(3, of: session, on: transport, heldAt: point)
        #expect(await !session.isOpen)  // not before the model has been checked
        await transport.letGo(point)
        for call in calls { #expect(try await call.ended() == "ok") }
        #expect(await session.isOpen)
        #expect(await session.model == .ff680w)
        try await session.open()  // already open: nothing to do
        await session.close()
        #expect(await transport.events == Self.opened + ["FIN ", "close"])
        try await checkReuse(of: session, on: transport)
    }

    @Test func overlappingOpensGetTheSameError() async throws {
        let transport = GatedTransport()
        let model = await transport.scanner.infoBody
        await transport.scanner.configure { $0.infoBody = Data("#PRDh007DS-780N".utf8) + Data([0]) }
        let session = ScannerSession(transport: transport)
        let calls = try await overlappingOpens(2, of: session, on: transport, heldAt: "INFO")
        await transport.letGo("INFO")
        for call in calls { #expect(try await call.ended() == #"unsupportedModel(Optional("DS-780N"))"#) }
        #expect(await transport.events == Self.opened + ["FIN ", "close"])
        #expect(await !session.isOpen)

        await transport.scanner.configure { $0.infoBody = model }
        try await checkReuse(of: session, on: transport)

        await transport.refuseCommandMode()
        let before = await transport.events.count
        let refused = try await overlappingOpens(2, of: session, on: transport, heldAt: "FS X")
        await transport.letGo("FS X")
        for call in refused { #expect(try await call.ended() == "didNotEnterCommandMode") }
        #expect(await Array(transport.events.dropFirst(before)) == ["open", "FS X", "close"])  // no mode to leave
        await transport.refuseCommandMode(false)
        try await checkReuse(of: session, on: transport)
    }

    /// Cancelling one caller, whether or not it started the attempt, returns at once and leaves the others theirs.
    @Test(arguments: [0, 1, 2]) func cancellingOneOpenLeavesTheOthers(which: Int) async throws {
        let transport = GatedTransport()
        let session = ScannerSession(transport: transport)
        let calls = try await overlappingOpens(3, of: session, on: transport, heldAt: "INFO")
        calls[which].cancel()
        #expect(try await calls[which].ended() == cancelled)
        #expect(await transport.isHeld("INFO"))
        await transport.letGo("INFO")
        for (number, call) in calls.enumerated() where number != which { #expect(try await call.ended() == "ok") }
        #expect(await session.isOpen)
        await session.close()
        #expect(await transport.events == Self.opened + ["FIN ", "close"])
    }

    @Test(arguments: setupPoints) func openEndsWhenEveryCallerCancels(point: String, released: [String]) async throws {
        let transport = GatedTransport()
        let session = ScannerSession(transport: transport)
        let calls = try await overlappingOpens(2, of: session, on: transport, heldAt: point)
        calls[0].cancel()
        #expect(try await calls[0].ended() == cancelled)
        calls[1].cancel()
        // Given up, but not over: the last caller waits until the scanner is free again.
        try #require(try await eventually { await session.isEnding })
        let query = Call { _ = try await session.status() }
        #expect(try await query.ended() == "notConnected")
        #expect(calls[1].outcome == nil)
        await transport.letGo(point)
        #expect(try await calls[1].ended() == cancelled)
        #expect(await transport.events == released)
        #expect(await !session.isOpen)
        try await checkReuse(of: session, on: transport)
    }

    /// Until the scanner has been checked nothing else reaches it: a scan let through here would feed paper on a
    /// scanner the session then refuses.
    @Test(arguments: setupPoints.map(\.point)) func nothingRunsBeforeTheScannerIsChecked(point: String) async throws {
        let transport = GatedTransport()
        await transport.scanner.configure { $0.infoBody = Data("#PRDh007DS-780N".utf8) + Data([0]) }
        let session = ScannerSession(transport: transport)
        let opening = try await overlappingOpens(1, of: session, on: transport, heldAt: point)[0]
        let early = [Call { try await session.scan(ScanSettings()) { _ in } }, Call { _ = try await session.status() },
                     Call { _ = try await session.info() }, Call { _ = try await session.command(.status) },
                     Call { _ = try await session.maintenanceReport() }]
        for call in early { #expect(try await call.ended() == "sessionBusy") }
        #expect(await !session.isOpen)
        #expect(await session.model == nil)
        await transport.letGo(point)
        #expect(try await opening.ended() == #"unsupportedModel(Optional("DS-780N"))"#)
        #expect(await transport.events == Self.opened + ["FIN ", "close"])
    }

    // MARK: - Closing

    /// One close ends the attempt for every caller, and nobody returns before the scanner is free.
    @Test(arguments: setupPoints) func closeDuringSetupReleasesOnce(point: String, released: [String]) async throws {
        let transport = GatedTransport()
        let session = ScannerSession(transport: transport)
        let opens = try await overlappingOpens(2, of: session, on: transport, heldAt: point)
        let closes = [Call { await session.close() }, Call { await session.close() }]
        try #require(try await eventually { await session.closeCallers == 2 })
        // Opened again before the first attempt has let go: it waits, and gets an attempt of its own.
        let next = Call { try await session.open() }
        try #require(try await eventually { await session.closeCallers == 3 })
        #expect((opens + closes + [next]).allSatisfy { $0.outcome == nil })
        await transport.letGo(point)
        for call in opens { #expect(try await call.ended() == cancelled) }
        for call in closes { #expect(try await call.ended() == "ok") }
        #expect(try await next.ended() == "ok")
        #expect(await session.isOpen)
        await session.close()
        #expect(await transport.events == released + Self.opened + ["FIN ", "close"])
    }

    @Test(arguments: ["FIN ", "close"]) func overlappingClosesReleaseOnce(point: String) async throws {
        let transport = GatedTransport()
        let session = ScannerSession(transport: transport)
        try await session.open()
        await transport.hold(point)
        let first = Call { await session.close() }
        try #require(try await eventually { await transport.isHeld(point) })
        #expect(await !session.isOpen)
        let second = Call { await session.close() }
        try #require(try await eventually { await session.closeCallers == 1 })
        #expect(first.outcome == nil && second.outcome == nil)
        await transport.letGo(point)
        #expect(try await first.ended() == "ok")
        #expect(try await second.ended() == "ok")
        #expect(await transport.events == Self.opened + ["FIN ", "close"])
        try await checkReuse(of: session, on: transport)
    }

    /// The exchange on the wire finishes; a query still waiting for its turn never reaches a closing scanner.
    @Test func closeRefusesQueuedQueries() async throws {
        let transport = GatedTransport()
        await transport.scanner.configure { $0.statusBody = Data("#ERRADF PE  ".utf8) }
        let session = ScannerSession(transport: transport)
        try await session.open()
        await transport.hold("STAT body")
        let active = Call { _ = try await session.status() }
        try #require(try await eventually { await transport.isHeld("STAT body") })
        let queued = Call { _ = try await session.capabilities() }
        try #require(try await eventually { await session.queuedExchanges == 1 })
        let close = Call { await session.close() }
        try #require(try await eventually { await !session.isOpen })
        let late = Call { _ = try await session.status() }
        #expect(try await late.ended() == "notConnected")
        await transport.letGo("STAT body")
        #expect(try await active.ended() == "ok")
        #expect(try await queued.ended() == "notConnected")
        #expect(try await close.ended() == "ok")
        #expect(await transport.events == Self.opened + ["STAT", "STAT body", "FIN ", "close"])
    }

    @Test func overlappingClosesCancelARunningScanOnce() async throws {
        let transport = GatedTransport()
        await transport.scanner.configure { $0.feedsForever = true }
        let session = ScannerSession(transport: transport)
        try await session.open()
        await transport.hold("IMG ")
        let scan = Call { try await session.scan(ScanSettings()) { _ in } }
        try #require(try await eventually { await transport.isHeld("IMG ") })
        let first = Call { await session.close() }
        try #require(try await eventually { await !session.isOpen })
        #expect(await session.isScanning)  // until it has sent CAN
        let second = Call { await session.close() }
        try #require(try await eventually { await session.closeCallers == 1 })
        await transport.letGo("IMG ")
        #expect(try await scan.ended() == cancelled)
        #expect(try await first.ended() == "ok")
        #expect(try await second.ended() == "ok")
        #expect(await !session.isScanning)
        #expect(await transport.events.suffix(4) == ["IMG ", "CAN ", "FIN ", "close"])
        for once in ["CAN ", "FIN ", "close"] { #expect(await transport.count(once) == 1) }
        await transport.scanner.configure { $0.feedsForever = false }
        try await checkReuse(of: session, on: transport)
    }

    /// Control mode can't be restored after maintenance: the session closes itself, once, and sends the scanner no
    /// `FIN ` in a mode it can't know, whether or not `close()` was already waiting for the wire.
    @Test(arguments: [true, false]) func failedMaintenanceReleasesOnce(closing: Bool) async throws {
        let transport = GatedTransport()
        let session = ScannerSession(transport: transport)
        try await session.open()
        await transport.hold("FS Z")
        let report = Call { _ = try await session.maintenanceReport() }
        try #require(try await eventually { await transport.isHeld("FS Z") })
        await transport.refuseCommandMode()
        let close = closing ? Call { await session.close() } : nil
        if closing { try #require(try await eventually { await !session.isOpen }) }
        await transport.letGo("FS Z")
        #expect(try await report.ended() == "didNotEnterCommandMode")
        if let close { #expect(try await close.ended() == "ok") }
        #expect(await !session.isOpen)
        #expect(await session.model == nil)
        #expect(await transport.events.suffix(2) == ["FS X", "close"])
        #expect(await transport.count("close") == 1)
        await transport.refuseCommandMode(false)
        try await checkReuse(of: session, on: transport)
    }

    @Test func closingAClosedSessionIsHarmless() async throws {
        let transport = GatedTransport()
        let session = ScannerSession(transport: transport)
        await session.close()
        await session.close()
        #expect(await transport.events.allSatisfy { $0 == "close" })
        try await checkReuse(of: session, on: transport)
    }
}

/// ``NetworkTransport`` on its own: a claim in progress is not an open connection, and giving one up never leaves the
/// scanner locked.
@Suite(.timeLimit(.minutes(1)), .loopbackSockets) struct NetworkClaimTests {
    /// A server that holds its lock reply until the test lets it go.
    private func heldLock() async throws -> (server: ISTestServer, transport: NetworkTransport, letGo: @Sendable () -> Void) {
        let (gate, release) = AsyncStream<Void>.makeStream()
        let server = try ISTestServer(scanner: SimulatedScanner(), lockReply: {
            for await _ in gate { break }
            return ISPacket(type: ISPacketType.lock.reply, payload: Data([ESCI2.acknowledge]))
        })
        let port = try await server.start()
        return (server, NetworkTransport(host: "127.0.0.1", port: port, timeout: patience), { release.finish() })
    }

    @Test func aClaimInProgressIsNotOpen() async throws {
        let (server, transport, letGo) = try await heldLock()
        defer { letGo(); server.stop() }
        let first = Call { try await transport.open() }
        try #require(try await eventually { server.packetTypes == [.lock] })
        let second = Call { try await transport.open() }
        #expect(try await second.ended() == "sessionBusy")
        let early = Call { _ = try await transport.transfer([ESCI2.enterCommandMode], replyLength: 1) }
        #expect(try await early.ended() == "notConnected")
        letGo()
        #expect(try await first.ended() == "ok")
        try await transport.open()  // open now: nothing to do
        await transport.close()
        #expect(server.packetTypes == [.lock, .unlock])
    }

    @Test(arguments: [true, false]) func aClaimGivenUpAfterTheLockUnlocks(byClosing: Bool) async throws {
        let (server, transport, letGo) = try await heldLock()
        defer { letGo(); server.stop() }
        let open = Call { try await transport.open() }
        try #require(try await eventually { server.packetTypes == [.lock] })
        let close = byClosing ? Call { await transport.close() } : nil
        if byClosing { try #require(try await eventually { await transport.isAbandoningClaim }) } else { open.cancel() }
        letGo()
        #expect(try await open.ended() == cancelled)
        if let close { #expect(try await close.ended() == "ok") }
        #expect(server.packetTypes == [.lock, .unlock])
        try await transport.open()
        await transport.close()
        #expect(server.packetTypes == [.lock, .unlock, .lock, .unlock])
    }

    /// Before the lock there is nothing to release, so giving up doesn't wait for a scanner that says nothing.
    @Test(arguments: [true, false]) func aClaimGivenUpBeforeTheLockEndsAtOnce(byClosing: Bool) async throws {
        let server = try ISTestServer(scanner: SimulatedScanner(), sendsHello: false)
        let port = try await server.start()
        defer { server.stop() }
        let transport = NetworkTransport(host: "127.0.0.1", port: port, timeout: .seconds(600))
        let open = Call { try await transport.open() }
        try #require(try await eventually { server.connectionCount == 1 })
        if byClosing { await transport.close() } else { open.cancel() }
        #expect(try await open.ended() == cancelled)
        #expect(server.packetTypes.isEmpty)
    }

    /// `NWConnection` ignores a `start()` that follows a `cancel()` without a word, so a claim given up that early
    /// must not wait to hear from it.
    @Test func aClaimGivenUpBeforeItConnectsEnds() async throws {
        let server = try ISTestServer(scanner: SimulatedScanner())
        let port = try await server.start()
        defer { server.stop() }
        let transport = NetworkTransport(host: "127.0.0.1", port: port, timeout: .seconds(600))
        let open = Call {
            withUnsafeCurrentTask { $0?.cancel() }
            try await transport.open()
        }
        #expect(try await open.ended() == cancelled)
        #expect(server.connectionCount == 0)
        try await transport.open()
        await transport.close()
        #expect(server.packetTypes == [.lock, .unlock])
    }
}

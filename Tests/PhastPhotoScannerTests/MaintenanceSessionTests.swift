import Foundation
import Network
import PhastPhotoProtocol
import PhastPhotoScanner
import PhastPhotoTesting
import Testing

/// Log mode entries and hold the first maintenance INFO until another query is queued.
private actor MaintenanceTransport: ScannerTransport {
    nonisolated let maintenanceModeDelay: Duration? = .zero
    nonisolated let pollInterval = Duration.zero
    let scanner = SimulatedScanner()
    enum Fault { case none, refused, results, recovery, rejected, malformedAck, ignored, lostReply }
    let fault: Fault
    private(set) var events: [String] = []
    private var waiting: CheckedContinuation<Void, Never>?
    var paused: Bool { waiting != nil }
    func resume() { waiting?.resume(); waiting = nil }
    init(_ fault: Fault) { self.fault = fault }
    func open() async throws {}
    func close() async { await scanner.markClosed() }
    func transfer(_ chunks: [Data], replyLength: Int) async throws -> Data {
        let data = chunks.reduce(into: Data()) { $0.append($1) }
        if data == ESCI2.enterCommandMode {
            if fault == .recovery && !events.isEmpty { return Data([0x15]) }
            events.append("FS X")
        } else if data == ESCI2.enterMaintenanceMode {
            events.append("FS Z")
            if fault == .refused { return Data([0x15]) }
        } else if !data.isEmpty {
            let command = String(decoding: data.prefix(4), as: UTF8.self)
            if fault == .none && events.last == "FS Z" { await withCheckedContinuation { waiting = $0 } }
            events.append(command)
            if fault == .results && command == "RESA" {
                return SimulatedScanner.header("INVD", bodyLength: 0, fields: "")
            }
            if command == "PARA" {
                switch fault {
                case .rejected: return SimulatedScanner.header("PARA", bodyLength: 0, fields: "#parFAIL")
                case .malformedAck: return SimulatedScanner.header("PARA", bodyLength: 0, fields: "#parOKAY")
                case .ignored: return SimulatedScanner.header("PARA", bodyLength: 0, fields: "#parOK  ")
                case .lostReply:
                    _ = try await scanner.handle(data, replyLength: replyLength)
                    throw ScannerError.timedOut
                default: break
                }
            }
        }
        return try await scanner.handle(data, replyLength: replyLength)
    }
}

@Suite(.timeLimit(.minutes(1))) struct MaintenanceSessionTests {
    @Test(.loopbackSockets) func selectedWiFiRouteWritesOneFieldAndVerifiesEachChange() async throws {
        let scanner = SimulatedScanner()
        let server = try ISTestServer(scanner: scanner)
        let port = try await server.start()
        defer { server.stop() }
        let selected = DiscoveredScanner(name: "Test", endpoint: .hostPort(host: "127.0.0.1",
                                         port: NWEndpoint.Port(rawValue: port)!), txtRecord: ["mdl": "FF-680W"])
        let route = ScannerConnection.Route.bonjour(selected)
        let sleep = try await route.setSleepTimer(minutes: 11)
        #expect(sleep.power?.sleepMinutes == 11 && sleep.power?.powerOffMinutes == 0)
        let power = try await route.setPowerOffTimer(minutes: 30)
        #expect(power.power?.sleepMinutes == 11 && power.power?.powerOffMinutes == 30)
        #expect(power.rollerKit?.used == 5)
        #expect(await scanner.parameterBlocks == [Data("#SAVd011".utf8), Data("#POFd030".utf8)])
        let reset = try await route.resetRollerCounter(expectedCount: 5)
        #expect(reset.rollerKit?.used == 0 && reset.rollerKit?.life == 200000)
        #expect(reset.counts == power.counts && reset.power == power.power)
        #expect(await scanner.parameterBlocks.last == Data("#ADFRKITx0000000".utf8))
        let change = ["INFO", "FIN ", "INFO", "CAPA", "RESA", "PARA", "RESA", "FIN ", "FIN "]
        #expect(await scanner.commands == change + change + change)
        #expect(server.packetTypes.filter { $0 == .unlock }.count == 3)
    }

    @Test func noWritesForInvalidStaleOrUnchangedRequests() async throws {
        let scanner = SimulatedScanner()
        await scanner.configure {
            $0.maintenanceCapabilities = Data("#SAVRANGd005d020#POFLISTd000d060#ADFRKITx0000000xFFFFFFF".utf8)
        }
        try await ScannerSession.withSession(transport: SimulatedTransport(scanner: scanner)) { session in
            let report = try await session.setSleepTimer(minutes: 10)
            #expect(report.power?.sleepRange == 5...20)
            try await session.setPowerOffTimer(minutes: 0)
            for minutes in [Int.min, 0, 4, 21, Int.max] {
                await #expect(throws: ScannerMaintenanceError.invalidTimer) { try await session.setSleepTimer(minutes: minutes) }
            }
            for minutes in [-1, 30, Int.max] {
                await #expect(throws: ScannerMaintenanceError.invalidTimer) { try await session.setPowerOffTimer(minutes: minutes) }
            }
            await #expect(throws: ScannerMaintenanceError.rollerCountChanged) {
                try await session.resetRollerCounter(expectedCount: 4)
            }
            #expect(try await session.status().isReady)
            #expect(await scanner.parameterBlocks.isEmpty)
            try await session.setSleepTimer(minutes: 5)
            try await session.setSleepTimer(minutes: 20)
            try await session.setPowerOffTimer(minutes: 60)
            try await session.setPowerOffTimer(minutes: 0)
            try await session.resetRollerCounter(expectedCount: 5)
            try await session.resetRollerCounter(expectedCount: 0)
            let expected = ["#SAVd005", "#SAVd020", "#POFd060", "#POFd000", "#ADFRKITx0000000"]
            #expect(await scanner.parameterBlocks == expected.map { Data($0.utf8) })
        }
    }

    @Test func failedWritesAreNeverReplayed() async throws {
        for fault in [MaintenanceTransport.Fault.rejected, .malformedAck, .ignored, .lostReply] {
            let transport = MaintenanceTransport(fault)
            try await ScannerSession.withSession(transport: transport) { session async throws -> Void in
                if fault == .lostReply {
                    await #expect(throws: ScannerError.self) { try await session.resetRollerCounter(expectedCount: 5) }
                } else {
                    let expected: ScannerMaintenanceError = fault == .ignored ? .unverified : .rejected
                    await #expect(throws: expected) { try await session.resetRollerCounter(expectedCount: 5) }
                }
                #expect(await transport.events.filter { $0 == "PARA" }.count == 1)
                #expect(try await session.status().isReady)
            }
        }
    }

    @Test func cancellationBeforeResetRestoresControlWithoutSendingParameters() async throws {
        let transport = MaintenanceTransport(.none)
        try await ScannerSession.withSession(transport: transport) { session in
            let task = Task { try await session.resetRollerCounter(expectedCount: 5) }
            try #require(try await eventually { await transport.paused })
            task.cancel()
            await transport.resume()
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(await transport.scanner.parameterBlocks.isEmpty)
            #expect(try await session.status().isReady)
        }
    }

    @Test(.loopbackSockets) func selectedWiFiScannerReadsAndReleases() async throws {
        let scanner = SimulatedScanner()
        let server = try ISTestServer(scanner: scanner)
        let port = try await server.start()
        defer { server.stop() }
        let selected = DiscoveredScanner(name: "Test", endpoint: .hostPort(host: "127.0.0.1",
                                         port: NWEndpoint.Port(rawValue: port)!), txtRecord: ["mdl": "FF-680W"])
        let report = try await selected.readHealth(viaMaintenance: true)
        #expect(report.counts?.feederSheets == 5)
        #expect(report.rollerKit?.warningAt == 198000)
        #expect(await scanner.commands == ["INFO", "FIN ", "INFO", "CAPA", "RESA", "FIN ", "FIN "])
        #expect(server.packetTypes.first == .lock && server.packetTypes.last == .unlock)
    }

    @Test func readHoldsWireUntilControlModeIsRestored() async throws {
        let transport = MaintenanceTransport(.none)
        await transport.scanner.configure { $0.maxChunk = 3 }
        try await ScannerSession.withSession(transport: transport) { session in
            let report = Task { try await session.maintenanceReport() }
            try #require(try await eventually { await transport.paused })
            let status = Task { try await session.status() }
            await transport.resume()
            #expect(try await report.value.counts?.feederSheets == 5)
            #expect(try await status.value.isReady)
        }
        #expect(await transport.events == ["FS X", "INFO", "FIN ", "FS Z", "INFO", "CAPA", "RESA", "FIN ", "FS X", "STAT", "FIN "])
        #expect(await transport.scanner.parameterBlocks.isEmpty)
    }

    @Test func failedReadsRestoreControlOrClose() async throws {
        for fault in [MaintenanceTransport.Fault.refused, .results, .recovery] {
            let transport = MaintenanceTransport(fault)
            let session = ScannerSession(transport: transport)
            try await session.open()
            await #expect(throws: ScannerError.self) { try await session.maintenanceReport() }
            if fault == .recovery {
                #expect(await !session.isOpen)
                #expect(await transport.scanner.closed)
            } else {
                #expect(try await session.status().isReady)
                #expect(await transport.events.suffix(2) == ["FS X", "STAT"])
            }
            await session.close()
        }
    }

    @Test func onlyTestedModelCanEnterMaintenance() async throws {
        let scanner = SimulatedScanner()
        await scanner.configure { $0.infoBody = Data("#PRDh006ES-400".utf8) }
        try await ScannerSession.withSession(transport: SimulatedTransport(scanner: scanner)) { session in
            await #expect(throws: ScannerError.self) { try await session.maintenanceReport() }
        }
        #expect(await scanner.commands == ["INFO", "FIN "])
    }
}

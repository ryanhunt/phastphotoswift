import Network
import PhastPhotoTesting
import PhastPhotoWiFi
import Testing

@Suite(.timeLimit(.minutes(1)), .loopbackSockets)
struct WiFiDocumentTests {
    @Test func documentFromSelectedEndpoint() async throws {
        let scanner = SimulatedScanner()
        await scanner.configure {
            $0.imageReplies = ScannerSessionTests.onePrintDuplex(fakeScanJPEG(), fakeScanJPEG())
        }
        let server = try ISTestServer(scanner: scanner)
        let port = try await server.start()
        defer { server.stop() }

        let selected = DiscoveredScanner(name: "EPSON FF-680W",
                                         endpoint: .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!),
                                         txtRecord: ["mdl": "FF-680W"])
        let transport = NetworkTransport(endpoint: selected.endpoint, timeout: patience)
        try await ScannerSession.withSession(transport: transport) { session in
            let capabilities = try await session.scannerCapabilities()
            try capabilities.validate(.document)
            var pages = [ScannedPage]()
            for try await page in session.pages(.document) { pages.append(page) }
            #expect(pages.map(\.side) == [.a, .b])
            #expect(pages.map(\.index) == [0, 0])
        }
        #expect(await scanner.commands.last == "FIN ")
        #expect(server.packetTypes.last == .unlock)
    }
}

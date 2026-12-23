import Foundation
import PhastPhotoProtocol
import PhastPhotoTesting
import Testing
@testable import PhastPhotoWiFi

/// Session behaviour learned from SANE's epsonds backend and its bug reports, for models other than the FF-680W.
@Suite struct OtherModelSessionTests {
    static let es60w = Data("#ADFTYPEFEED#ADFAMAXd850i0003600#PRDh006ES-60W".utf8) + Data([0, 0])
    let settings = ScanSettings(duplex: false, maximumLengthInches: 12, hardwareCrop: false)

    func portable() async -> SimulatedScanner {
        let scanner = SimulatedScanner()
        await scanner.configure {
            $0.infoBody = Self.es60w
            $0.needsRestartAfterScan = true
        }
        await scanner.load(prints: [.placeholder(duplex: false)])
        return scanner
    }

    @Test func secondScanInOneSession() async throws {
        let scanner = await portable()
        try await ScannerSession.withSession(transport: SimulatedTransport(scanner: scanner)) { session in
            let first = try await session.scan(settings) { _ in }
            await scanner.load(prints: [.placeholder(duplex: false)])
            let second = try await session.scan(settings) { _ in }
            #expect(first.pageCount == 1)
            #expect(second.pageCount == 1)
        }
        #expect(await scanner.commands == ["INFO", "CAPA", "STAT", "PARA", "TRDT", "IMG ", "IMG ", "FIN ",
                                           "CAPA", "STAT", "PARA", "TRDT", "IMG ", "IMG ", "FIN "])
    }

    @Test func statusAfterAScanIsFresh() async throws {
        let scanner = await portable()
        try await ScannerSession.withSession(transport: SimulatedTransport(scanner: scanner)) { session in
            try await session.scan(settings) { _ in }
            async let first = session.status()
            async let second = session.status()
            let ready = try await [first.isReady, second.isReady]
            #expect(ready == [true, true])
        }
        #expect(await scanner.commands.filter { $0 == "FIN " }.count == 2)  // one restart, one close
    }

    @Test func theFF680WIsNotRestarted() async throws {
        let scanner = SimulatedScanner()
        await scanner.load(prints: [.placeholder(duplex: false)])
        try await ScannerSession.withSession(transport: SimulatedTransport(scanner: scanner)) { session in
            try await session.scan(settings) { _ in }
            _ = try await session.status()
        }
        #expect(await scanner.commands.filter { $0 == "FIN " }.count == 1)
    }

    @Test func cancelledOnTheScanner() async throws {
        let scanner = SimulatedScanner()
        await scanner.configure { $0.imageReplies = [.init(fields: ""), .init(fields: "#atnCAN ")] }
        try await ScannerSession.withSession(transport: SimulatedTransport(scanner: scanner)) { session in
            await #expect {
                try await session.scan(settings) { _ in }
            } throws: { error in
                if case ScannerError.cancelledOnScanner = error { true } else { false }
            }
        }
        #expect(await Array(scanner.commands.suffix(2)) == ["CAN ", "FIN "])
    }

    @Test(arguments: [(3, true), (4, false)])
    func busyInfoIsAskedAgain(busyReplies: Int, opens: Bool) async throws {
        let scanner = SimulatedScanner()
        await scanner.configure { $0.busyInfoReplies = busyReplies }
        let session = ScannerSession(transport: SimulatedTransport(scanner: scanner))
        await session.setBusyRetryDelay(.zero)
        if opens {
            try await session.open()
            #expect(await session.model == .ff680w)
        } else {
            await #expect(throws: ScannerError.self) { try await session.open() }
        }
        await session.close()
        #expect(await scanner.commands == ["INFO", "INFO", "INFO", "INFO", "FIN "])
    }
}

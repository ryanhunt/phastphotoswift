import Foundation
import os
import PhastPhotoProtocol
import PhastPhotoScanner
import PhastPhotoTesting  // not @testable: this is what an app's tests can do
import Testing

@Suite struct PublicSimulatorTests {
    @Test func aLoadedStackScansInOrderAndTheSessionEndsCleanly() async throws {
        let scanner = SimulatedScanner()
        await scanner.load(prints: [.placeholder(seed: 1), .placeholder(seed: 7)])
        let session = ScannerSession(transport: SimulatedTransport(scanner: scanner))
        try await session.open()
        #expect(try await session.info().productName == ScannerModel.ff680w.name)
        #expect(await session.model == .ff680w)
        let log = OSAllocatedUnfairLock<[ScannedPage]>(initialState: [])
        let summary = try await session.scan(.photoDefaults) { page in log.withLock { $0.append(page) } }
        await session.close()
        let pages = log.withLock { $0 }

        #expect(pages.map(\.index) == [0, 0, 1, 1])
        #expect(pages.map(\.side) == [.a, .b, .a, .b])  // the back first, then the picture
        #expect(pages.allSatisfy { $0.width == 2550 && $0.height == 1200 })
        #expect(summary.pageCount == 4 && !summary.stoppedEarly)
        #expect(await scanner.commands.last == "FIN ")
        #expect(await scanner.closed)
    }

    @Test func singleSidedPrintsSendOnlySideA() async throws {
        let scanner = SimulatedScanner()
        await scanner.load(prints: [SimulatedPrint(singleSided: fakeScanJPEG()), .placeholder(duplex: false)])
        let sides = OSAllocatedUnfairLock<[ScanSide]>(initialState: [])
        _ = try await ScannerSession.withSession(transport: SimulatedTransport(scanner: scanner)) { session async throws in
            try await session.scan(.photoDefaults) { page in sides.withLock { $0.append(page.side) } }
        }
        #expect(sides.withLock { $0 } == [.a, .a])
    }

    @Test func anEmptyFeederShowsInTheStatusUntilPrintsAreLoaded() async throws {
        let scanner = SimulatedScanner()
        await scanner.setFeederEmpty()
        let session = ScannerSession(transport: SimulatedTransport(scanner: scanner))
        try await session.open()
        #expect(try await session.status().isReady == false)
        await scanner.load(prints: [.placeholder()])
        #expect(try await session.status().isReady)
        await session.close()
    }

    @Test func breakingAReplyRuleThrowsWhereARealScannerWouldHang() async throws {
        let scanner = SimulatedScanner()
        let transport = SimulatedTransport(scanner: scanner)
        _ = try await transport.transfer([ESCI2.enterCommandMode], replyLength: 1)
        await #expect(throws: SimulatedScanner.Violation.self) {
            try await transport.transfer([Data("INFOx0000000".utf8)], replyLength: 4096)  // header and body in one reply
        }
    }
}

import Foundation
import os
import PhastPhotoProtocol
import PhastPhotoTesting
import Testing
@testable import PhastPhotoWiFi

/// Scans of the flatbed. The settings and the end of the transfer follow SANE's epsonds backend; the `INFO` and `CAPA`
/// are an ET-2710's. No glass scan has been tried on hardware.
@Suite struct GlassScanTests {
    /// A scanner with a feeder and a glass, unlike the ET-2710's in every number.
    static let bothInfo = Data("#ADFAMAXd850i0003600#FB ALGNCNTR#FB AREAi0001200i0001700#PRDh007DS-1630".utf8) + Data([0])

    func capabilities(_ scanner: SimulatedScanner) async -> ScannerCapabilities {
        await ScannerCapabilities(info: ScannerInfo(fields: ESCI2Fields(parsing: scanner.infoBody)),
                                  fields: ESCI2Fields(parsing: scanner.capabilitiesBody))
    }

    @Test func limitsOfTheET2710() async throws {
        let c = await capabilities(SimulatedScanner(.et2710))
        #expect(c.info.model?.name == "L3150 Series")  // shares PID 1143 with the ET-2710
        #expect(c.info.hasGlass && !c.info.hasDocumentFeeder && c.maximumSize == nil)
        #expect(c.glassSize?.widthInches == 8.5 && c.glassSize?.lengthInches == 11.7)
        #expect(c.glassResolutions == .list([75, 150, 300, 600, 1200]))
        try c.validate(.glass)
        for change: (inout ScanSettings) -> Void in [
            { $0.resolution = 400 },  // only on the other axis
            { $0.widthInches = 8.6 }, { $0.maximumLengthInches = 11.8 }, { $0.colorMode = .red }, { $0.source = .feeder },
            { $0.duplex = true }, { $0.hardwareCrop = true }, { $0.hardwareDeskew = true },
            { $0.doubleFeedDetection = .level1 }, { $0.cropMargin = 1 }, { $0.widthInches = 0.01 },
        ] {
            var settings = ScanSettings.glass
            change(&settings)
            #expect(throws: ScanSettings.ValidationError.self) { try c.validate(settings) }
        }
    }

    /// `RSMS` narrows what the whole scanner can do.
    @Test func theGlassHasItsOwnResolutions() {
        let c = ScannerCapabilities(info: ScannerInfo(fields: ESCI2Fields(parsing: Self.bothInfo)),
                                    fields: ESCI2Fields(parsing: Data("#FB RSMSLISTd300#RSMLISTd300d600#RSSLISTd300d600".utf8)))
        #expect(c.supportsResolution(600) && !c.supportsGlassResolution(600) && c.supportsGlassResolution(300))
    }

    @Test func parameterBlock() async {
        let printer = await capabilities(SimulatedScanner(.et2710))
        #expect(String(decoding: ScanSettings.glass.parameterBlock(for: printer), as: UTF8.self)
            == "#FB #COLC024#FMTJPG #JPGd090#GMMUG18#RSMd300#RSSd300#ACQi0000000i0000000i0002544i0003510#BSZi1048576")
        var fine = ScanSettings.glass
        fine.resolution = 1200
        #expect(String(decoding: fine.parameterBlock(for: printer), as: UTF8.self)
            .contains("#RSMi0001200#RSSi0001200#ACQi0000000i0000000i0010200i0014040"))
        // no alignment given: from the corner, as SANE does (the feeder's default is the middle)
        let plain = ScannerCapabilities(info: ScannerInfo(fields: ESCI2Fields(parsing: Data("#FB AREAd850i0001170".utf8))),
                                        fields: ESCI2Fields())
        var small = ScanSettings.glass
        small.widthInches = 4
        #expect(String(decoding: small.parameterBlock(for: plain), as: UTF8.self).contains("#ACQi0000000i0000000i0001200i0003510"))
        // centred on the glass's own width, not the feeder's
        let both = ScannerCapabilities(info: ScannerInfo(fields: ESCI2Fields(parsing: Self.bothInfo)), fields: ESCI2Fields())
        #expect(String(decoding: ScanSettings.glass.parameterBlock(for: both), as: UTF8.self)
            .contains("#ACQi0000528i0000000i0002544i0003510"))
    }

    @Test func sideModesKeepOneSide() {
        for mode in SideMode.allCases { #expect(ScanSettings.glass.with(sideMode: mode) == .glass) }
    }

    /// Two pages, one after the other: each scan stops at `#pen` (the simulator throws if asked for more), and the
    /// session isn't restarted in between.
    @Test func onePagePerScan() async throws {
        let scanner = SimulatedScanner(.et2710)
        await scanner.configure { $0.needsRestartAfterScan = true }
        let pages = OSAllocatedUnfairLock<[ScannedPage]>(initialState: [])
        try await ScannerSession.withSession(transport: SimulatedTransport(scanner: scanner)) { session in
            for _ in 0 ..< 2 {
                await scanner.placeOnGlass()
                let summary = try await session.scan(.glass) { page in pages.withLock { $0.append(page) } }
                #expect(summary.pageCount == 1)
                #expect(!summary.stoppedEarly)
            }
        }
        let scan = ["CAPA", "STAT", "PARA", "TRDT", "IMG ", "IMG ", "IMG "]
        #expect(await scanner.commands == ["INFO"] + scan + scan + ["FIN "])
        let page = try #require(pages.withLock { $0 }.first)
        #expect(page.side == .a && page.width == 2544 && page.height == 3510 && !page.hardwareCropped)
        #expect(page.jpeg == fakeScanJPEG(width: 2544, requestedHeight: 3510))
    }

    /// The page is complete before `onPage` runs, so a failure there leaves nothing to cancel.
    @Test func aFailingHandlerSendsNoCancel() async throws {
        struct Failure: Error {}
        let scanner = SimulatedScanner(.et2710)
        await scanner.placeOnGlass()
        try await ScannerSession.withSession(transport: SimulatedTransport(scanner: scanner)) { session in
            await #expect(throws: Failure.self) { try await session.scan(.glass) { _ in throw Failure() } }
        }
        #expect(await !scanner.commands.contains("CAN "))
    }

    @Test func aScanCancelledMidPageSendsCancel() async throws {
        let scanner = SimulatedScanner(.et2710)
        await scanner.placeOnGlass()
        await scanner.configure { $0.cancelGlassScan() }
        try await ScannerSession.withSession(transport: SimulatedTransport(scanner: scanner)) { session in
            await #expect(throws: ScannerError.self) { try await session.scan(.glass) { _ in } }
        }
        #expect(await Array(scanner.commands.suffix(3)) == ["IMG ", "CAN ", "FIN "])
    }

    /// The feeder's errors don't stop a glass scan; anything else does.
    @Test(arguments: [("#ERRADF PE  ", "", true), ("#ERRADF OPN ", "", true), ("", "#nrdBUSY", false),
                      ("#ERRFB  ERR ", "", false), ("#ERRADF PE  #ERRFB  ERR ", "", false)])
    func statusBeforeAGlassScan(body: String, header: String, scans: Bool) async throws {
        let scanner = SimulatedScanner(.et2710)
        await scanner.configure {
            $0.infoBody = Self.bothInfo
            $0.statusBody = Data(body.utf8)
            $0.statusHeaderFields = header
        }
        await scanner.placeOnGlass()
        try await ScannerSession.withSession(transport: SimulatedTransport(scanner: scanner)) { session in
            if scans {
                let summary = try await session.scan(.glass) { _ in }
                #expect(summary.pageCount == 1)
            } else {
                await #expect(throws: ScannerError.self) { try await session.scan(.glass) { _ in } }
            }
        }
        #expect(await scanner.commands.contains("TRDT") == scans)
    }

    /// Checked or not, a scanner without a glass is refused before `PARA`.
    @Test(arguments: [ScannerSession.ModelRequirement.listed, .unchecked])
    func theFF680WHasNoGlass(requirement: ScannerSession.ModelRequirement) async throws {
        let scanner = SimulatedScanner()
        try await ScannerSession.withSession(transport: SimulatedTransport(scanner: scanner), requiredModel: requirement) { session in
            await #expect {
                try await session.scan(.glass) { _ in }
            } throws: { error in
                if case ScannerError.noGlass("FF-680W") = error { true } else { false }
            }
        }
        #expect(await scanner.commands == ["INFO", "FIN "])
        #expect(throws: ScanSettings.ValidationError.self) { try ScanSettings.glass.validate() }
    }

    @Test func uncheckedSessionsReadTheGlassSize() async throws {
        let scanner = SimulatedScanner(.et2710)
        await scanner.placeOnGlass()
        try await ScannerSession.withSession(transport: SimulatedTransport(scanner: scanner), requiredModel: .unchecked) { session in
            let summary = try await session.scan(.glass) { _ in }
            #expect(summary.pageCount == 1)
        }
        #expect(await scanner.commands.prefix(3) == ["INFO", "CAPA", "STAT"])
    }

    @Test func aWatchRefusesTheGlass() async {
        let scanner = SimulatedScanner(.et2710)
        await #expect(throws: ScanSettings.ValidationError.feederOnly("a watch")) {
            try await ScannerWatch(settings: .glass) { SimulatedTransport(scanner: scanner) }.run { _ in }
        }
        #expect(await scanner.commands.isEmpty)
    }
}

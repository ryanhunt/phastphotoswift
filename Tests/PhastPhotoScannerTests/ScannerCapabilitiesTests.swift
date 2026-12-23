import Foundation
import PhastPhotoProtocol
import PhastPhotoScanner
import PhastPhotoTesting
import Testing

@Suite struct ScannerCapabilitiesTests {
    // Synthetic dimensions and choices deliberately differ from the FF-680W.
    static let info = Data("#ADFALGNLEFT#ADFAMINd100d100#ADFAMAXi0001200i0001800#PRDh006FF-640".utf8) + Data([0, 0])
    static let capa = "#ADFDPLX#ADFCRP SKEW#COLLISTC024M008#FMTLISTJPG RAW #GMMLISTUG18"
        + "#JPGRANGd050d095#CRPRANGi-000003i0000003#RSMLISTd225d300d600#RSSRANGd200d400"

    func capabilities(_ body: String = Self.capa) -> ScannerCapabilities {
        ScannerCapabilities(info: ScannerInfo(fields: ESCI2Fields(parsing: Self.info)),
                            fields: ESCI2Fields(parsing: Data(body.utf8)))
    }

    @Test func feederAndBothAxes() throws {
        let c = capabilities()
        #expect(c.minimumSize?.widthInches == 1)
        #expect(c.maximumSize?.lengthInches == 18)
        #expect(c.supportsDuplex && c.feederFlags.contains("SKEW"))
        #expect(c.imageFormats == ["JPG", "RAW"])
        #expect(c.colorModes == [.color, .gray])
        #expect(c.supportsResolution(225))
        #expect(!c.supportsResolution(600))
        #expect(!c.supportsResolution(250))
        #expect(c.cropMargins == .range(-3...3))
        let valid = ScanSettings(resolution: 225, maximumLengthInches: 15, widthInches: 10, cropMargin: -3)
        try c.validate(valid)
        for change: (inout ScanSettings) -> Void in [
            { $0.hardwareDeskew = true; $0.doubleFeedDetection = .level1 },
            { $0.widthInches = 13 }, { $0.maximumLengthInches = 19 }, { $0.colorMode = .red },
            { $0.gamma = .linear }, { $0.cropMargin = 4 }, { $0.jpegQuality = 96 },
            { $0.widthInches = .infinity }, { $0.resolution = 600 }
        ] {
            var settings = valid
            change(&settings)
            #expect(throws: ScanSettings.ValidationError.self) { try c.validate(settings) }
        }
    }

    @Test func malformedOrMissingChoicesDoNotAuthorizeScanning() {
        for body in ["", "#RSMRANGd300d100", "#RSMRANGd300", "#RSMLISTd300NOPE"] {
            #expect(capabilities(body).mainResolutions == nil)
        }
        for body in ["", Self.capa.replacingOccurrences(of: "JPG ", with: "RAW "),
                     Self.capa.replacingOccurrences(of: "DPLX", with: "PEDT")] {
            #expect(throws: ScanSettings.ValidationError.self) {
                try capabilities(body).validate(ScanSettings(maximumLengthInches: 15))
            }
        }
    }

    @Test func imageLimitAndOptionalControls() throws {
        let body = Data("#ADFAREAd850i0001550#IMXi0002550i0003600".utf8)
        let c = ScannerCapabilities(info: ScannerInfo(fields: ESCI2Fields(parsing: body)),
                                    fields: ESCI2Fields(parsing: Data("#RSMLISTd300#RSSLISTd300#FMTJPG #COLC024".utf8)))
        let settings = ScanSettings(duplex: false, maximumLengthInches: 12, hardwareCrop: false)
        try c.validate(settings)
        let block = String(decoding: settings.parameterBlock(for: c), as: UTF8.self)
        #expect(block.hasPrefix("#ADF#COLC024#FMTJPG #RSM"))
        var longer = settings
        longer.maximumLengthInches = 13
        #expect(throws: ScanSettings.ValidationError.unsupportedSetting("IMX")) { try c.validate(longer) }
    }

    @Test func simulatedFastFotoReportsBothAxes() async throws {
        let scanner = SimulatedScanner()
        try await ScannerSession.withSession(transport: SimulatedTransport(scanner: scanner)) { session in
            let c = try await session.scannerCapabilities()
            #expect(c.maximumSize?.lengthInches == 240)
            #expect(c.maximumPixels?.height == 65535)
            #expect(c.colorModes == Set(ScanSettings.ColorMode.allCases))
            #expect(ScanSettings.supportedResolutions.allSatisfy(c.supportsResolution))
            try c.validate(.photo)
        }
    }

    @Test func printerWithFeederUsesAdvertisedSettings() async throws {
        let scanner = SimulatedScanner()
        await scanner.configure {
            $0.infoBody = Data("#ADFAMAXd850i0001400#PRDh008PID 08BC".utf8)
            $0.capabilitiesBody = Data("#RSMLISTd300#RSSLISTd300#FMTJPG #COLM008".utf8)
        }
        await scanner.load(prints: [.placeholder(duplex: false)])
        try await ScannerSession.withSession(transport: SimulatedTransport(scanner: scanner)) { session in
            #expect(await session.model?.kind == .allInOne)
            let settings = ScanSettings(colorMode: .gray, duplex: false, maximumLengthInches: 12, hardwareCrop: false)
            let result = try await session.scan(settings) { _ in }
            #expect(result.pageCount == 1)
        }
        let block = try #require(await scanner.parameterBlocks.first)
        #expect(String(decoding: block, as: UTF8.self).hasPrefix("#ADF#COLM008#FMTJPG "))
    }

    @Test func printerWithoutFeederAllowsQueriesOnly() async throws {
        let scanner = SimulatedScanner()
        await scanner.configure { $0.infoBody = Data("#PRDh008PID 1135".utf8) }
        try await ScannerSession.withSession(transport: SimulatedTransport(scanner: scanner)) { session in
            let info = try await session.info()
            #expect(info.model?.kind == .allInOne && !info.hasDocumentFeeder)
            _ = try await session.capabilities()
            _ = try await session.status()
            await #expect { try await session.scan(ScanSettings()) { _ in } } throws: { error in
                if case ScannerError.noDocumentFeeder("PID 1135") = error { return true }
                return false
            }
        }
        #expect(await scanner.commands == ["INFO", "CAPA", "STAT", "FIN "])
    }

    @Test func untestedModelPreflightAndRetry() async throws {
        let scanner = SimulatedScanner()
        await scanner.configure {
            $0.infoBody = Self.info
            $0.capabilitiesBody = Data(Self.capa.utf8)
            $0.acceptsBlockSize = false
        }
        await scanner.load(prints: [.placeholder(seed: 1)])
        try await ScannerSession.withSession(transport: SimulatedTransport(scanner: scanner)) { session in
            let c = try await session.scannerCapabilities()
            #expect(c.info.model == .ff640)
            await #expect(throws: ScanSettings.ValidationError.self) {
                try await session.scan(ScanSettings()) { _ in }
            }
            #expect(await scanner.commands == ["INFO", "CAPA", "CAPA"])
            try await session.scan(ScanSettings(resolution: 225, maximumLengthInches: 15, widthInches: 10)) { _ in }
        }
        let blocks = await scanner.parameterBlocks.map { String(decoding: $0, as: UTF8.self) }
        try #require(blocks.count == 2)
        #expect(blocks[0] == blocks[1] + "#BSZi1048576")
        #expect(blocks[1].hasPrefix("#ADFDPLXCRP #COL"))
        #expect(blocks[1].hasSuffix("#ACQi0000000i0000000i0002250i0003375"))
    }

    /// Models other than the FF-680W get `d` resolutions up to 999 dpi, as SANE sends them, and `i` above.
    @Test func resolutionForm() {
        func block(_ dpi: Int, _ c: ScannerCapabilities?) -> String {
            String(decoding: ScanSettings(resolution: dpi, maximumLengthInches: 15).parameterBlock(for: c), as: UTF8.self)
        }
        #expect(block(300, capabilities()).contains("#RSMd300#RSSd300#ACQ"))
        #expect(block(1200, capabilities()).contains("#RSMi0001200#RSSi0001200#ACQ"))
        #expect(block(300, nil).contains("#RSMi0000300#RSSi0000300#ACQ"))
    }

    /// SANE sends the DS-1730 no gamma, even though a scanner may list some.
    @Test func fixedColorSendsNoGamma() throws {
        func capabilities(_ name: String) -> ScannerCapabilities {
            let info = Data("#ADFAMAXd850i0001800#PRDh007\(name)".utf8) + Data([0])
            let capa = "#COLC024#FMTJPG #GMMUG10UG18#RSMLISTd300#RSSLISTd300"
            return ScannerCapabilities(info: ScannerInfo(fields: ESCI2Fields(parsing: info)),
                                       fields: ESCI2Fields(parsing: Data(capa.utf8)))
        }
        var settings = ScanSettings(duplex: false, maximumLengthInches: 12, hardwareCrop: false)
        try capabilities("DS-1730").validate(settings)
        #expect(!String(decoding: settings.parameterBlock(for: capabilities("DS-1730")), as: UTF8.self).contains("#GMM"))
        #expect(String(decoding: settings.parameterBlock(for: capabilities("DS-1630")), as: UTF8.self).contains("#GMMUG18"))
        settings.gamma = .linear
        try capabilities("DS-1630").validate(settings)
        #expect(throws: ScanSettings.ValidationError.unsupportedSetting("GMM")) {
            try capabilities("DS-1730").validate(settings)
        }
    }
}

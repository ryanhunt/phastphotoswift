import Foundation
import Testing
@testable import PhastPhotoProtocol

@Suite struct SettingsValidationTests {
    @Test func rejectsLengthTimesDpiOver65535() {
        // 240 in is the longest allowed length; 240 x 300 = 72000 lines does not fit in 16 bits
        let tooLong = ScanSettings(resolution: 300, maximumLengthInches: 240)
        #expect(throws: ScanSettings.ValidationError.scanTooLong(inches: 240, resolution: 300)) { try tooLong.validate() }
        // 109 in x 600 dpi = 65400 passes, 110 in x 600 = 66000 does not
        #expect(throws: Never.self) { try ScanSettings(resolution: 600, maximumLengthInches: 109).validate() }
        #expect(throws: ScanSettings.ValidationError.self) { try ScanSettings(resolution: 600, maximumLengthInches: 110).validate() }
    }

    @Test func defaultsStayValid() throws {
        try ScanSettings().validate()
        try ScanSettings(resolution: 600).validate()  // 36 in x 600 dpi
    }

    @Test func photoDefaultsUseNormalSpeedAt600() throws {
        let d = ScanSettings.photoDefaults
        #expect(d.resolution == 600 && d.colorMode == .color)
        #expect(d.hardwareDeskew && d.doubleFeedDetection == .level3)
        #expect(d.jpegQuality == 90 && d.widthInches == 8.5 && d.duplex)
        try d.validate()
        #expect(d.feederFlags == "DPLXSKEWCRP PEDTDFL3")
        #expect(d.maximumLengthInches == 15.5)
    }

    @Test func sideModeSetsDuplex() {
        #expect(ScanSettings.photoDefaults.with(sideMode: .fast).duplex == false)
        #expect(ScanSettings.photoDefaults.with(sideMode: .back).duplex == false)
        #expect(ScanSettings.photoDefaults.with(sideMode: .both).duplex)
        #expect(ScanSettings.photoDefaults.with(sideMode: .picture).duplex)
    }
}

@Suite struct SideModeTests {
    @Test func duplexMapping() {
        #expect(SideMode.allCases.map(\.duplex) == [true, true, false, false])  // picture both back fast
    }

    @Test func whichSideIsThePicture() {
        #expect(SideMode.picture.pictureSide == .b && SideMode.picture.backSide == .a)
        #expect(SideMode.both.pictureSide == .b && SideMode.both.backSide == .a)
        #expect(SideMode.back.pictureSide == nil && SideMode.back.backSide == .a)
        #expect(SideMode.fast.pictureSide == .a && SideMode.fast.backSide == nil)  // face down: A is the picture
        #expect(SideMode.fast.role(of: .a) == .picture && SideMode.fast.role(of: .b) == nil)
        #expect(SideMode.back.role(of: .b) == nil)
    }

    @Test func relabelAndFilter() {
        #expect(SideMode.fast.relabelled(.a) == .b)
        #expect(SideMode.picture.relabelled(.a) == .a)
        #expect(SideMode.picture.keeps(.b) && !SideMode.picture.keeps(.a))
        #expect(SideMode.back.keeps(.a) && !SideMode.back.keeps(.b))
        #expect(SideMode.both.keeps(.a) && SideMode.both.keeps(.b))
        #expect(SideMode.fast.keeps(.b))
    }
}

@Suite struct MessageTests {
    @Test func friendlyStatus() {
        func status(_ s: String) -> ScannerStatus { ScannerStatus(fields: ESCI2Fields(parsing: Data(s.utf8))) }
        #expect(status("").friendlyMessage == "Ready.")
        #expect(status("#ERRADF PE  ").friendlyMessage == "Feeder is empty: load photos face up.")
        #expect(status("#ERRADF PJ  ").friendlyMessage.hasPrefix("Paper jam"))
        #expect(status("#ERRCOVROPEN").friendlyMessage.hasPrefix("Scanner reports:"))
        let busy = ScannerStatus(fields: ESCI2Fields(), headerFields: ESCI2Fields(parsing: Data("#nrdBUSY".utf8)))
        #expect(busy.friendlyMessage.hasPrefix("The scanner is busy"))
        let other = ScannerStatus(fields: ESCI2Fields(), headerFields: ESCI2Fields(parsing: Data("#nrdRSVD".utf8)))
        #expect(other.friendlyMessage == "The scanner isn't ready (RSVD).")
    }

    @Test func serialNumberIsRedactedByDefault() {
        let info = ScannerInfo(fields: ESCI2Fields(parsing: TokenParsingTests.info))
        let hidden = info.displayFields().map { "\($0.key)=\($0.value)" }.joined(separator: "\n")
        #expect(!hidden.contains("X0AB000000"))
        #expect(hidden.contains("S/N=[redacted]"))
        #expect(info.displayFields(showSerial: true).contains { $0.key == "S/N" && $0.value.contains("X0AB000000") })
    }
}

@Suite struct ScanProfileTests {
    @Test func templatesMatchTheNamedPresets() {
        #expect(ScanSettings.photo == ScanSettings(profile: .photos))
        #expect(ScanSettings.document == ScanSettings(profile: .documents))
        #expect(ScanSettings.photo.resolution == 600 && ScanSettings.document.resolution == 300)
        #expect(ScanSettings.document.feederFlags == "DPLXSKEWCRP PEDTDFL1")
        for template in [ScanSettings.photo, .document] {
            #expect(template.duplex && template.hardwareCrop && template.hardwareDeskew)
            #expect(ESCI2Fields(parsing: template.parameterBlock()).first("COL") == [.word("C024")])
        }
    }

    @Test func lengthsTrackResolutionUntilOverridden() throws {
        var docs = ScanSettings.documentDefaults
        #expect(docs.maximumLengthInches == 36)
        docs.resolution = 600
        #expect(docs.maximumLengthInches == 15.5)
        #expect(ESCI2Fields(parsing: docs.parameterBlock())["ACQ"] == [[.integer(0), .integer(0), .integer(5100), .integer(9300)]])
        docs.maximumLengthInches = 36
        docs.resolution = 300
        docs.resolution = 600
        #expect(docs.maximumLengthInches == 36)
        #expect(ScanSettings(resolution: 600).maximumLengthInches == 36)
        #expect(ScanSettings(profile: .photos, resolution: 300).maximumLengthInches == 15.5)
        for dpi in ScanSettings.supportedResolutions {
            for profile in ScanSettings.Profile.allCases {
                try ScanSettings(profile: profile, resolution: dpi).validate()
            }
        }
    }

    @Test func longDocumentLimits() throws {
        var s = ScanSettings.longDocumentDefaults
        #expect(s.resolution == 300 && s.duplex && !s.hardwareDeskew)
        #expect(s.feederFlags == "DPLXCRP PEDT")
        for (dpi, length) in [(200, 240), (240, 215), (300, 215), (360, 53), (400, 53), (600, 53)] {
            s.resolution = dpi
            try s.validate()
            #expect(s.maximumLengthInches == Double(length))
            let acq = ESCI2Fields(parsing: s.parameterBlock()).first("ACQ")
            #expect(acq?.last == .integer(dpi * length))
            var invalid = s
            invalid.maximumLengthInches += 1
            #expect(throws: ScanSettings.ValidationError.self) { try invalid.validate() }
        }
    }

    @Test func signedMarginsAreIndependentOfFeederFlags() throws {
        var settings = ScanSettings.photoDefaults
        #expect(!ESCI2Fields(parsing: settings.parameterBlock()).contains("CRP"))
        for value in [-20, -1, 0, 1, 20] {
            settings.cropMargin = value
            try settings.validate()
            for bsz in [true, false] {
                let f = ESCI2Fields(parsing: settings.parameterBlock(includingBlockSize: bsz))
                #expect(f.first("ADF")?.contains(.word("CRP ")) == true)
                #expect(f.first("CRP") == [.integer(value)])
                #expect(f.contains("BSZ") == bsz)
            }
        }
        for bad in [-21, 21] {
            settings.cropMargin = bad
            #expect(throws: ScanSettings.ValidationError.cropMarginOutOfRange(bad)) { try settings.validate() }
        }
        settings.cropMargin = 0
        settings.hardwareCrop = false
        #expect(throws: ScanSettings.ValidationError.cropMarginRequiresCrop) { try settings.validate() }
    }

    @Test func scannerColourAndGammaTokens() {
        let modes: [(ScanSettings.ColorMode, String)] = [(.color, "C024"), (.gray, "M008"), (.red, "R008"),
                                                        (.green, "G008"), (.blue, "B008")]
        for (mode, code) in modes {
            for gamma in ScanSettings.Gamma.allCases {
                let settings = ScanSettings(colorMode: mode, gamma: gamma)
                let f = ESCI2Fields(parsing: settings.parameterBlock())
                #expect(f.first("COL") == [.word(code)])
                #expect(f.first("GMM") == [.word(gamma == .linear ? "UG10" : "UG18")])
            }
        }
    }
}

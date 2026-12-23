import PhastPhotoProtocol
import Testing
@testable import phastphoto

@Suite struct ScanOptionsTests {
    @Test func shortcutsUseLibraryTemplates() throws {
        for (option, expected) in [("-photo", ScanSettings.photoDefaults), ("--photo", .photoDefaults),
                                   ("-document", .documentDefaults), ("--document", .documentDefaults)] {
            var args = [option, "--on-start", "--out", "scans"]
            let settings = try scanSettings(from: &args)
            #expect(settings == expected)
            #expect(args == ["--on-start", "--out", "scans"])
        }
        var args = ["--dpi", "600", "-document", "--gray", "--crop-margin", "-2"]
        let settings = try scanSettings(from: &args)
        #expect(args.isEmpty)
        #expect(settings.profile == .documents && settings.maximumLengthInches == 15.5)
        #expect(settings.colorMode == .gray && settings.cropMargin == -2)
    }

    @Test func fastFotoColorIsOptInAndPreservesPhotoSettings() throws {
        var args = ["-photo", "--fastfoto-color", "--crop-margin", "5", "--on-start"]
        let settings = try scanSettings(from: &args)
        var expected = ScanSettings.photo
        expected.fastFotoColor = true
        expected.cropMargin = 5
        #expect(settings == expected)
        #expect(args == ["--on-start"])
        for input in [["--gray", "--fastfoto-color"], ["-photo", "--fastfoto-color", "--color", "red"]] {
            var args = input
            #expect(throws: ScanSettings.ValidationError.fastFotoRequiresRGB) { try scanSettings(from: &args) }
        }
    }

    @Test func onlyOneTemplatePerScan() {
        for input in [["-photo", "-document"], ["-photo", "--photo"], ["-document", "-document"],
                      ["--preset", "long-documents", "--document"], ["-photo", "--preset", "photos"],
                      ["--glass", "-document"]] {
            var args = input
            #expect(throws: UsageError.self) { try scanSettings(from: &args) }
        }
    }

    @Test func profilesAndOverrides() throws {
        for profile in ScanSettings.Profile.allCases {
            var args = ["--preset", profile.rawValue, "--on-start", "--out", "scans"]
            let settings = try scanSettings(from: &args)
            #expect(settings == ScanSettings(profile: profile))
            #expect(args == ["--on-start", "--out", "scans"])
        }
        var args = ["--dpi", "600", "--double-feed", "off", "--preset", "documents", "--crop-margin", "-20",
                    "--colour", "green", "--gamma", "1.0", "--no-deskew"]
        let s = try scanSettings(from: &args)
        #expect(args.isEmpty)
        #expect(s.maximumLengthInches == 15.5 && s.doubleFeedDetection == .off)
        #expect(s.cropMargin == -20 && !s.hardwareDeskew)
        #expect(s.colorMode == .green && s.gamma == .linear)
        args = ["--preset", "long-documents", "--dpi", "200", "--length", "120", "--double-feed", "3", "--gray"]
        let long = try scanSettings(from: &args)
        #expect(long.maximumLengthInches == 120 && long.colorMode == .gray && long.doubleFeedDetection == .level3)
        args = ["--preset", "photos", "--no-hardware-crop", "--double-feed", "1", "--color", "rgb"]
        let photo = try scanSettings(from: &args)
        #expect(!photo.hardwareCrop && photo.doubleFeedDetection == .level1)
    }

    @Test func customSettingsDeferModelLimitsToTheSession() throws {
        var args = ["--dpi", "225", "--width", "10", "--crop-margin", "21"]
        let settings = try scanSettings(from: &args)
        #expect(settings.resolution == 225 && settings.widthInches == 10 && settings.cropMargin == 21)
    }

    @Test func invalidInputsFailBeforeConnecting() {
        for input in [["--preset", "unknown"], ["--preset", "photos", "--crop-margin", "21"], ["--crop-margin", "0.5"],
                      ["--crop-margin", "1", "--no-hardware-crop"], ["--double-feed", "2"],
                      ["--gray", "--color", "red"], ["--color", "other"], ["--gamma", "2.2"],
                      ["--preset", "long-documents", "--dpi", "600", "--length", "54"],
                      ["--no-deskew", "--deskew"], ["--color"], ["--glass", "--deskew"], ["--glass", "--double-feed", "1"],
                      ["--glass", "--crop-margin", "2"], ["--glass", "--fastfoto-color", "--gray"]] {
            var args = input
            #expect(throws: (any Error).self) { try scanSettings(from: &args) }
        }
    }

    @Test func glass() throws {
        var args = ["--glass", "--out", "scans"]
        #expect(try scanSettings(from: &args) == .glass)
        #expect(args == ["--out", "scans"])
        args = ["--glass", "--dpi", "1200", "--gray", "--width", "4", "--length", "6", "--quality", "95"]
        let settings = try scanSettings(from: &args)
        #expect(args.isEmpty && settings.source == .glass && settings.resolution == 1200 && settings.colorMode == .gray)
        #expect(settings.widthInches == 4 && settings.maximumLengthInches == 6 && settings.jpegQuality == 95)
    }
}

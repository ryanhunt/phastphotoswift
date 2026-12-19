import Foundation
import PhastPhotoProtocol
import Testing

@Suite struct FastFotoColorTests {
    /// The Windows FastFoto 2.1.20 USB capture, expressed as contiguous runs of output values.
    @Test func matchesCapturedColorParameters() throws {
        let red = Data(0...14) + Data(16...209) + Data(209...255)
        let greenBlue = Data(0...52) + Data(52...141) + Data(143...255)
        var expected = Data("#GMMUG10#GMTRED h100".utf8) + red
        expected += Data("#GMTGRN h100".utf8) + greenBlue
        expected += Data("#GMTBLU h100".utf8) + greenBlue
        expected += Data("#CMXUM08h009".utf8) + Data([32, 0, 0, 0, 32, 0, 0, 0, 32, 0, 0, 0])

        let settings = ScanSettings(fastFotoColor: true)
        try settings.validate()
        let normal = ScanSettings().parameterBlock()
        let gamma = try #require(normal.range(of: Data("#GMMUG18".utf8)))
        var block = normal
        block.replaceSubrange(gamma, with: expected)
        #expect(settings.parameterBlock() == block)
    }

    @Test func optInOnly() throws {
        var settings = ScanSettings.photoDefaults
        #expect(!settings.fastFotoColor)
        for gamma in ScanSettings.Gamma.allCases {
            settings.gamma = gamma
            let original = settings.parameterBlock()
            let fields = ESCI2Fields(parsing: original)
            #expect(fields["GMM"] == [[.word(gamma.rawValue)]])
            #expect(fields["GMT"].isEmpty && fields["CMX"].isEmpty)
            settings.fastFotoColor = true
            let fast = ESCI2Fields(parsing: settings.with(sideMode: .fast).parameterBlock(includingBlockSize: false))
            #expect(fast["GMM"] == [[.word("UG10")]])
            #expect(fast["GMT"].count == 3 && fast["CMX"].count == 1)
            #expect(fast["BSZ"].isEmpty && fast["RSM"] == fields["RSM"])
            settings.fastFotoColor = false
            #expect(settings.parameterBlock() == original)
        }
        #expect(throws: ScanSettings.ValidationError.fastFotoRequiresRGB) {
            try ScanSettings(colorMode: .gray, fastFotoColor: true).validate()
        }
    }
}

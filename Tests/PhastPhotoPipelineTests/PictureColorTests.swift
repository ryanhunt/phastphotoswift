import Foundation
import PhastPhotoImaging
import PhastPhotoPipeline
import Testing

@Suite struct PictureColorTests {
    @Test(arguments: [true, false])
    func pictureAndEnhancedCopyKeepProfile(hardwareCropped: Bool) async throws {
        let pipeline = PrintPipeline(settings: .init(enhancement: .init(), metadata: .init(album: "Test"),
                                                    pictureColor: .convert(to: .sRGB, assumingUntagged: .displayP3)),
                                     analyzer: FakeAnalyzer(rotation: .init(degrees: 90, decided: true)))
        let result = try await pipeline.process(index: 0, mode: .both, picture: Scans.picture(),
                                                back: Scans.backWithStamp(), hardwareCropped: hardwareCropped)
        let saved = try #require(result.picture?.saved)
        for jpeg in [saved.jpeg, try #require(saved.enhanced)] {
            #expect(try RGBProfile.embedded(in: jpeg) == .sRGB)
            #expect(PhotoOrientation.rotation(of: jpeg) == 90)
            #expect(try PhotoMetadata.read(from: jpeg).album == "Test")
        }
        let back = try #require(result.back?.saved)
        #expect(try RGBProfile.embedded(in: back.jpeg) == nil)
    }
}

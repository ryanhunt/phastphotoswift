import Foundation
import ImageIO
import PhastPhotoProtocol
import PhastPhotoScanner
import Testing

struct ScannerProductImageTests {
    @Test(arguments: [
        (ScannerModel.ff680w, true, "epson-ff680w-ready.png"),
        (ScannerModel.ff680w, false, "epson-ff680w-off.png"),
        (ScannerModel.ff640, true, "epson-ff640-ready.png"),
        (ScannerModel.ff640, false, "epson-ff640-off.png"),
    ])
    func bundledImageMatchesModelAndPowerState(model: ScannerModel, isPoweredOn: Bool, filename: String) throws {
        let url = try #require(model.productImageURL(isPoweredOn: isPoweredOn))
        #expect(url.lastPathComponent == filename)

        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        #expect(properties[kCGImagePropertyPixelWidth as String] as? Int == 320)
        #expect(properties[kCGImagePropertyPixelHeight as String] as? Int == 320)
        #expect(properties[kCGImagePropertyHasAlpha as String] as? Bool == true)
    }

    @Test func modelWithoutBundledArtworkReturnsNil() throws {
        let model = try #require(ScannerModel.named("DS-530"))
        #expect(model.productImageURL(isPoweredOn: true) == nil)
        #expect(model.productImageURL(isPoweredOn: false) == nil)
    }
}

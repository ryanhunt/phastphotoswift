import Foundation
import PhastPhotoProtocol
import PhastPhotoScanner
import Testing

struct ScannerProductImageTests {
    /// Kept so that apps still build. Deprecated itself, so that calling the old method gives no warning here.
    @available(*, deprecated)
    @Test(arguments: [true, false])
    func noModelHasAPicture(isPoweredOn: Bool) throws {
        for model in [ScannerModel.ff680w, .ff640, try #require(ScannerModel.named("DS-530"))] {
            #expect(model.productImageURL(isPoweredOn: isPoweredOn) == nil)
        }
    }
}

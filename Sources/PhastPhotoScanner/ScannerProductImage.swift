import Foundation
import PhastPhotoProtocol

extension ScannerModel {
    /// Always nil. The package no longer includes scanner pictures; a later version removes this method.
    @available(*, deprecated, message: "The package no longer includes scanner pictures. Use your own picture or symbol.")
    public func productImageURL(isPoweredOn: Bool) -> URL? { nil }
}

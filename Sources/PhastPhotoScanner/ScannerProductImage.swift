import Foundation
import PhastPhotoProtocol

extension ScannerModel {
    /// The bundled transparent product PNG for the supplied power state, if available for this model.
    ///
    /// The FF-680W and FF-640 are shown with their trays extended when powered on and retracted
    /// when powered off. This lookup uses the caller's power state and can run without a scanner connection.
    public func productImageURL(isPoweredOn: Bool) -> URL? {
        let prefix: String
        switch self {
        case .ff680w: prefix = "epson-ff680w"
        case .ff640: prefix = "epson-ff640"
        default: return nil
        }
        let state = isPoweredOn ? "ready" : "off"
        return Bundle.module.url(forResource: "\(prefix)-\(state)", withExtension: "png")
    }
}

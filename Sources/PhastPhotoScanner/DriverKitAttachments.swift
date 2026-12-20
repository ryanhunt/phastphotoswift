#if os(iOS) || os(macOS)
import Foundation
import PhastPhotoProtocol
import PhastPhotoWiFi
import CPhastPhotoDriverKit

extension USBTransport {
    /// One live driver service. Discard after unplug, sleep, reset or driver replacement.
    public struct Attachment: Identifiable, Hashable, Sendable {
        /// Temporary I/O Registry entry ID. Never persist it or use it to match Wi-Fi devices.
        public let id: UInt64
        public let driverBundleID: String?
        public let vendorID: UInt16?
        public let productID: UInt16?

        /// Briefly claim this attachment and read the same INFO report available over Wi-Fi.
        /// Match only a nonempty, unique ScannerInfo.serialNumber.
        public func readInfo() async throws -> ScannerInfo {
            try await readInfo(using: USBTransport(attachment: self))
        }

        func readInfo(using transport: any ScannerTransport) async throws -> ScannerInfo {
            try Task.checkCancellation()
            let info = try await ScannerSession.withSession(transport: transport) { session in
                try await session.info()
            }
            try Task.checkCancellation()
            return info
        }

        /// Some Epson products share a USB ID. Confirm the model with INFO.
        public var models: [ScannerModel] {
            guard let vendorID, vendorID == ScannerModel.epsonVendorID, let productID else { return [] }
            return ScannerModel.withUSBProductID(Int(productID))
        }
    }

    /// Lists services without claiming them. Pass the embedded driver's bundle ID to scope the list.
    public static func attachedScanners(driverBundleID: String) throws -> [Attachment] {
        try driverServices(driverBundleID: driverBundleID)
    }

    // Only legacy single-scanner callers may omit the bundle ID.
    static func driverServices(driverBundleID: String?) throws -> [Attachment] {
        try Task.checkCancellation()
        guard driverBundleID?.utf8.contains(0) != true, driverBundleID?.isEmpty != true else {
            throw ScannerError.connectionFailed("Invalid driver bundle ID.")
        }
        var result: [Attachment] = []
        let status = ppusb_enumerate(driverBundleID) { id, vendor, product in
            result.append(Attachment(id: id, driverBundleID: driverBundleID,
                                     vendorID: vendor == 0 ? nil : vendor, productID: product == 0 ? nil : product))
        }
        try DriverKitPipes.check(status, during: "enumerate")
        try Task.checkCancellation()
        guard Set(result.map(\.id)).count == result.count else {
            throw ScannerError.connectionFailed("Ambiguous USB attachments. List the scanners again.")
        }
        // Only the FF-680W has a single-product personality. iPadOS can hide
        // its properties from direct reads while allowing a scoped property match.
        guard result.contains(where: { $0.vendorID == nil || $0.productID == nil }) else { return result }
        let vendor = UInt16(ScannerModel.epsonVendorID)
        let product = UInt16(ScannerModel.ff680w.usbProductID)
        var matches = Set<UInt64>()
        let lookup = ppusb_enumerate_model(driverBundleID, vendor, product) { id, _, _ in
            matches.insert(id)
        }
        try DriverKitPipes.check(lookup, during: "match Epson model")
        try Task.checkCancellation()
        return result.map { device in
            guard matches.contains(device.id) else { return device }
            return Attachment(id: device.id, driverBundleID: driverBundleID, vendorID: vendor, productID: product)
        }
    }

    static func select(_ requested: Attachment?, from devices: [Attachment]) throws -> Attachment {
        let matches = devices.filter { requested == nil || $0.id == requested?.id }
        guard matches.count == 1, let device = matches.first, device.id != 0,
              requested == nil || device == requested else {
            throw ScannerError.connectionFailed("Select one connected USB scanner from a fresh list.")
        }
        return device
    }
}
#endif

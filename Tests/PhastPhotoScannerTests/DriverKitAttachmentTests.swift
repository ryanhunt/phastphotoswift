#if os(macOS) || os(iOS)
import Testing
@testable import PhastPhotoScanner

@Suite struct DriverKitAttachmentTests {
    private let bundle = "com.example.phastphoto.tests.no-such-driver"

    private func device(_ id: UInt64, product: UInt16 = 0x016B) -> USBTransport.Attachment {
        .init(id: id, driverBundleID: bundle, vendorID: 0x04B8, productID: product)
    }

    @Test func identicalModelsOnAHub() throws {
        let a = device(1), b = device(2)
        #expect(a.startCapability == .usbInterrupt)
        #expect(device(4, product: 0x015F).startCapability == .experimentalUSB)
        #expect(device(3, product: 0x016E).startCapability == .unverified)
        #expect(a.models == [.ff680w])
        #expect(device(3, product: 0x016E).models.count > 1)
        #expect(try USBTransport.select(nil, from: [a]) == a)
        #expect(try USBTransport.select(b, from: [a, b]) == b)
        #expect(try USBTransport.select(b, from: [b, a]) == b)
        #expect(throws: ScannerError.self) { try USBTransport.select(nil, from: [a, b]) }
        #expect(throws: ScannerError.self) { try USBTransport.select(b, from: [b, b]) }
    }

    @Test func unplugAndReplugRequireFreshChoice() throws {
        let a = device(1), b = device(2), replugged = device(3)
        let other = USBTransport.Attachment(id: 2, driverBundleID: "other.Driver", vendorID: b.vendorID,
                                            productID: b.productID)
        for snapshot in [[], [a], [other], [a, replugged], [device(2, product: 0x016E)]] {
            #expect(throws: ScannerError.self) { try USBTransport.select(b, from: snapshot) }
        }
        #expect(try USBTransport.select(replugged, from: [a, replugged]) == replugged)
    }

    @Test func scopeAndDisconnect() async throws {
        for invalid in ["", "example.Driver\0other"] {
            #expect(throws: ScannerError.self) { try USBTransport.attachedScanners(driverBundleID: invalid) }
        }
        #expect(try USBTransport.attachedScanners(driverBundleID: bundle).isEmpty)
        let stale = device(7)
        await #expect(throws: ScannerError.self) { try await USBTransport(attachment: stale).open() }
        await #expect(throws: ScannerError.self) { try await stale.readInfo() }
        await #expect(throws: ScannerError.self) {
            try await stale.withStart { _ in Issue.record("Opened a missing scanner") }
        }
    }
}
#endif

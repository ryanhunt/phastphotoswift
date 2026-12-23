import Foundation
import Testing
@testable import PhastPhotoProtocol

@Suite struct ScannerModelTests {
    @Test func startEvidenceIsTransportSpecific() {
        #expect(ScannerModel.ff680w.startCapability(over: .wifi) == .registeredWiFi)
        #expect(ScannerModel.ff680w.startCapability(over: .usb) == .usbInterrupt)
        #expect(ScannerModel.ff640.startCapability(over: .wifi) == .unavailable)
        #expect(ScannerModel.ff640.startCapability(over: .usb) == .experimentalUSB)
        for model in ScannerModel.all where model != .ff640 && model != .ff680w {
            #expect(model.startCapability(over: .wifi) == .unverified)
            #expect(model.startCapability(over: .usb) == .unverified)
        }
    }

    @Test func onlyTheFF680WIsTested() {
        #expect(ScannerModel.all.first == .ff680w)
        #expect(ScannerModel.all.filter(\.isTested) == [.ff680w])
        #expect(ScannerModel.ff680w.untestedNotice == nil)
        #expect(ScannerModel.named("DS-530")?.untestedNotice?.contains("DS-530 has not been tested") == true)
    }

    @Test func listedScannerAndPrinterCandidates() {
        #expect(ScannerModel.all.count == 81)
        #expect(Set(ScannerModel.all.map(\.name)).count == ScannerModel.all.count)
        let printers = ScannerModel.all.filter { $0.kind == .allInOne }
        #expect(printers.count == 20)
        for printer in printers {
            #expect(!printer.isTested && printer.untestedNotice != nil)
            #expect(ScannerModel.reporting(productName: printer.productName).contains(printer))
            #expect(ScannerModel.withUSBProductID(printer.usbProductID).contains(printer))
        }
        #expect(ScannerModel.named("DS-50000") == nil)
        #expect(ScannerModel.named("DS-5500") == nil)
        #expect(ScannerModel.reporting(productName: "PID 1135").map(\.name) == ["ET-2700 Series", "L4150 Series"])
        #expect(ScannerModel.reporting(productName: "FF-640") == [.ff640])
        #expect(ScannerModel.withUSBProductID(0x015F) == [.ff640])
        #expect(ScannerModel.ff640.untestedNotice != nil)
    }

    /// SANE's `epsonds.desc`, read 24 Dec 2026: 81 models, less the DS-5500 and DS-50000 (both untested there), with
    /// WF-8510/8590 as two.
    @Test func saneStatusFollowsItsDescriptionFile() {
        func names(_ status: ScannerModel.SANEStatus?) -> Set<String> {
            Set(ScannerModel.all.filter { $0.saneStatus == status }.map(\.name))
        }
        #expect(names(.complete).count == 65)
        #expect(names(.good) == ["DS-60000", "DS-510"])
        #expect(names(.untested) == ["DS-6500", "DS-7500", "DS-70000", "DS-560", "DS-40", "DS-760", "DS-860", "DS-520",
                                     "PX-M7050 Series", "WF-8510 Series", "WF-8590 Series", "PX-M7050FX Series",
                                     "WF-R8590 Series"])
        #expect(names(nil) == ["FF-640"])
        #expect(ScannerModel.all.filter { $0.saneStatus == .complete && !$0.isTested }.allSatisfy { $0.untestedNotice != nil })
    }

    @Test func productIDs() {
        #expect(ScannerModel.ff680w.usbProductID == 0x016B)
        #expect(ScannerModel.usbProductIDs.first == 0x016B)
        #expect(Set(ScannerModel.usbProductIDs).count == ScannerModel.usbProductIDs.count)
        #expect(Set(ScannerModel.usbProductIDs) == Set(ScannerModel.all.map(\.usbProductID)))
        #expect(ScannerModel.usbProductIDs.count == 64)
        #expect(ScannerModel.withUSBProductID(0x0145).map(\.name) == ["DS-6500", "DS-7500"])
        #expect(ScannerModel.withUSBProductID(0x016E).map(\.name) == ["ES-60W", "ES-60WW", "ES-60WB"])
    }

    @Test func perModelDifferences() {
        let small = ScannerModel.all.filter { $0.maximumBlockSize < ScanSettings.defaultBlockSize }.map(\.name)
        #expect(Set(small) == ["DS-70", "DS-80W", "ES-50", "ES-55R", "ES-60W", "ES-65WR", "ES-60WW", "ES-60WB"])
        #expect(ScannerModel.all.filter(\.hasFixedColor).map(\.name) == ["DS-1730"])
        #expect(ScannerModel.named("ES-50")?.maximumBlockSize == 262_144)
        #expect(ScannerModel.ff680w.maximumBlockSize == ScanSettings.defaultBlockSize)
        #expect(Set(ScannerModel.all.filter(\.backSideUpsideDown).map(\.name)) == ["DS-1610", "DS-1630", "DS-1660W"])
    }

    @Test func infoNamesTheModelAndTheFeeder() {
        let ff = ScannerInfo(fields: ESCI2Fields(parsing: Data("#ADFTYPEFEED#ADFDPLX1SCN#PRDh007FF-680W".utf8) + Data([0])))
        #expect(ff.model == .ff680w && ff.hasDocumentFeeder)
        let allInOne = ScannerInfo(fields: ESCI2Fields(parsing: Data("#PRDh008PID 1135".utf8)))
        #expect(allInOne.model?.kind == .allInOne)
        #expect(!allInOne.hasDocumentFeeder)
        #expect(ScannerInfo(fields: ESCI2Fields(parsing: Data("#ADFTYPEFEED".utf8))).model == nil)
    }

    #if os(macOS)
    /// The iPad driver's second personality lists every other model's product ID: the two lists must not drift.
    @Test func driverMatchesEveryListedProductID() throws {
        let plist = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Drivers/PhastPhotoUSBDriver/PhastPhotoUSBDriver/Info.plist")
        let info = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any])
        let personalities = try #require(info["IOKitPersonalities"] as? [String: [String: Any]])
        let ff = try #require(personalities["PhastPhotoUSBDriver"])
        let ff640 = try #require(personalities["PhastPhotoUSBDriverFF640"])
        #expect(ff640["idProduct"] as? Int == ScannerModel.ff640.usbProductID)
        let others = try #require(personalities["PhastPhotoUSBDriverESCI2"])
        #expect(ff["idProduct"] as? Int == ScannerModel.ff680w.usbProductID)
        #expect(others["idProductArray"] as? [Int] == Array(ScannerModel.usbProductIDs.dropFirst(2)))
        for personality in [ff, ff640, others] {
            #expect(personality["idVendor"] as? Int == ScannerModel.epsonVendorID)
            #expect(personality["bInterfaceNumber"] as? Int == 0 && personality["bConfigurationValue"] as? Int == 1)
        }
    }
    #endif
}

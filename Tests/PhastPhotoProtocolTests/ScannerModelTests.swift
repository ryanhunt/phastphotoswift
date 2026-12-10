import Foundation
import Testing
@testable import PhastPhotoProtocol

@Suite struct ScannerModelTests {
    @Test func onlyTheFF680WIsTested() {
        #expect(ScannerModel.all.first == .ff680w)
        #expect(ScannerModel.all.filter(\.isTested) == [.ff680w])
        #expect(ScannerModel.ff680w.untestedNotice == nil)
        #expect(ScannerModel.named("DS-530")?.untestedNotice?.contains("DS-530 has not been tested") == true)
    }

    /// SANE's list: 81 entries in epsonds.desc, with "WF-8510/8590 Series" split in two as epsonds.c has it.
    @Test func everySANEModelOnceByName() {
        #expect(ScannerModel.all.count == 82)
        #expect(Set(ScannerModel.all.map(\.name)).count == ScannerModel.all.count)
        #expect(ScannerModel.all.filter { $0.kind == .document }.count == 57)
        #expect(ScannerModel.all.filter { $0.kind == .receipt }.map(\.name) == ["RR-60", "RR-70W", "RR-600W", "RR-620W"])
        #expect(ScannerModel.all.filter { $0.kind == .allInOne }.count == 20)
        #expect(ScannerModel.named("FF-640") == nil)  // not ESC/I-2 as far as anyone has written down
    }

    @Test func allInOnesReportTheirProductIDAsPRD() {
        #expect(ScannerModel.named("DS-530")?.productName == "DS-530")
        #expect(ScannerModel.named("ET-2700 Series")?.productName == "PID 1135")
        #expect(ScannerModel.named("PX-M7050 Series")?.productName == "PID 08BC")
        #expect(ScannerModel.reporting(productName: "PID 1135").map(\.name) == ["ET-2700 Series", "L4150 Series"])
        #expect(ScannerModel.reporting(productName: "PID 08BC").count == 3)
        #expect(ScannerModel.reporting(productName: "FF-680W") == [.ff680w])
        #expect(ScannerModel.reporting(productName: "DS-780N").isEmpty)
    }

    @Test func productIDs() {
        #expect(ScannerModel.ff680w.usbProductID == 0x016B)
        #expect(ScannerModel.usbProductIDs.first == 0x016B)
        #expect(Set(ScannerModel.usbProductIDs).count == ScannerModel.usbProductIDs.count)
        #expect(Set(ScannerModel.usbProductIDs) == Set(ScannerModel.all.map(\.usbProductID)))
        #expect(ScannerModel.usbProductIDs.count == 63)
        #expect(ScannerModel.withUSBProductID(0x0145).map(\.name) == ["DS-5500", "DS-6500", "DS-7500"])
        #expect(ScannerModel.withUSBProductID(0x016E).map(\.name) == ["ES-60W", "ES-60WW", "ES-60WB"])
    }

    @Test func perModelDifferences() {
        let small = ScannerModel.all.filter { $0.maximumBlockSize < ScanSettings.defaultBlockSize }.map(\.name)
        #expect(Set(small) == ["DS-70", "DS-80W", "ES-50", "ES-55R", "ES-60W", "ES-65WR", "ES-60WW", "ES-60WB"])
        #expect(ScannerModel.named("ES-50")?.maximumBlockSize == 262_144)
        #expect(ScannerModel.ff680w.maximumBlockSize == ScanSettings.defaultBlockSize)
        #expect(Set(ScannerModel.all.filter(\.backSideUpsideDown).map(\.name)) == ["DS-1610", "DS-1630", "DS-1660W"])
    }

    @Test func infoNamesTheModelAndTheFeeder() {
        let ff = ScannerInfo(fields: ESCI2Fields(parsing: Data("#ADFTYPEFEED#ADFDPLX1SCN#PRDh007FF-680W".utf8) + Data([0])))
        #expect(ff.model == .ff680w && ff.hasDocumentFeeder)
        let allInOne = ScannerInfo(fields: ESCI2Fields(parsing: Data("#PRDh008PID 1135".utf8)))
        #expect(allInOne.model?.name == "ET-2700 Series")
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
        let others = try #require(personalities["PhastPhotoUSBDriverESCI2"])
        #expect(ff["idProduct"] as? Int == ScannerModel.ff680w.usbProductID)
        #expect(others["idProductArray"] as? [Int] == Array(ScannerModel.usbProductIDs.dropFirst()))
        for personality in [ff, others] {
            #expect(personality["idVendor"] as? Int == ScannerModel.epsonVendorID)
            #expect(personality["bInterfaceNumber"] as? Int == 0 && personality["bConfigurationValue"] as? Int == 1)
        }
    }
    #endif
}

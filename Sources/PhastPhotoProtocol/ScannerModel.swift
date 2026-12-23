import Foundation

/// An Epson scanner that speaks ESC/I-2, the command set this package uses.
///
/// **Only the FastFoto FF-680W has been tested with this package** (``isTested``).
/// The other entries are candidates for hardware testing.
///
/// The DS, ES, RR and printer entries are a subset of SANE’s epsonds list (sane-backends `doc/descriptions/epsonds.desc` and the model
/// table in `backend/epsonds.c`, master, read 11 Dec 2026; ``saneStatus`` 24 Dec 2026). Only facts are taken from there: model names, USB
/// product IDs, SANE's status, and the per-model differences below. For DS-560, DS-40,
/// DS-760 and DS-860 the two SANE files give different product IDs (the same four IDs, shuffled); this follows
/// `epsonds.desc`. USB matching is the same either way.
public struct ScannerModel: Hashable, Sendable, CustomStringConvertible {
    public enum Kind: String, Hashable, Sendable, CaseIterable {
        /// FastFoto photo scanner.
        case photo
        /// WorkForce DS and ES document scanners: sheet-fed, a few with a flatbed as well.
        case document
        /// RapidReceipt RR scanners.
        case receipt
        /// Multifunction printer. Most have only a glass.
        case allInOne
    }

    /// How well SANE's epsonds backend says it supports a model (`:status` in `epsonds.desc`). This is SANE's own
    /// claim about its own code: the file doesn't say who tested what. It says nothing about this package.
    public enum SANEStatus: String, Hashable, Sendable, CaseIterable {
        /// SANE: the backend supports everything the device can do.
        case complete
        /// SANE: usable for day-to-day work.
        case good
        /// SANE: may be supported, but couldn't be tested.
        case untested
    }

    /// The name people know, the same as Bonjour's TXT `mdl`: `FF-680W`, `DS-530`.
    public let name: String
    /// Expected `INFO` `#PRD`. Multifunction printers report a PID shared by several models.
    public let productName: String
    /// USB product ID. The vendor is always Epson (``epsonVendorID``). Some models share one.
    public let usbProductID: Int
    public let kind: Kind
    /// The largest image block (`#BSZ`) to ask for. SANE asks the small portable scanners (DS-70, DS-80W, ES-50,
    /// ES-55R, ES-60W, ES-65WR) for 256 KiB and every other model for 1 MiB. The ES-60WW and ES-60WB, colour variants of
    /// the ES-60W with its USB ID, get 256 KiB here too.
    public let maximumBlockSize: Int
    /// The second side of a duplex scan (SANE's back side, ``ScanSide/b`` here) comes out upside down: SANE turns it
    /// for these models (DS-1610, DS-1630, DS-1660W). This package doesn't; turn those pages 180° yourself.
    public let backSideUpsideDown: Bool
    /// The scanner applies its own tone curve and colour: SANE sends the DS-1730 no gamma (`#GMM`), so neither does
    /// this package.
    public let hasFixedColor: Bool
    /// SANE's rating, a hint for which model to try next. `nil` when SANE doesn't list the model (FF-640).
    /// Never a reason to call a model tested or supported here: that is ``isTested``.
    public let saneStatus: SANEStatus?
    /// Checked with this package on real hardware.
    public let isTested: Bool

    public var description: String { name }

    /// Epson's USB vendor ID.
    public static let epsonVendorID = 0x04B8

    init(_ name: String, _ usbProductID: Int, _ kind: Kind, blockSize: Int = 1 << 20,
         backSideUpsideDown: Bool = false, fixedColor: Bool = false, sane: SANEStatus? = .complete, tested: Bool = false) {
        self.name = name
        self.usbProductID = usbProductID
        self.kind = kind
        self.productName = kind == .allInOne ? String(format: "PID %04X", usbProductID) : name
        maximumBlockSize = blockSize
        self.backSideUpsideDown = backSideUpsideDown
        hasFixedColor = fixedColor
        saneStatus = sane
        isTested = tested
    }

    /// The FastFoto FF-680W, the one model tested with this package.
    public static let ff680w = ScannerModel("FF-680W", 0x016B, .photo, tested: true)

    /// USB and protocol identification from published reports (see docs/PROTOCOL.md). Untested.
    public static let ff640 = ScannerModel("FF-640", 0x015F, .photo, sane: nil)

    /// Every model this package accepts, the FF-680W first.
    public static let all: [ScannerModel] = [ff680w, ff640] + documentScanners + receiptScanners + allInOnes

    private static let small = 1 << 18

    private static let documentScanners: [ScannerModel] = [
        .init("DS-6500", 0x0145, .document, sane: .untested), .init("DS-7500", 0x0145, .document, sane: .untested),
        .init("DS-60000", 0x0146, .document, sane: .good), .init("DS-70000", 0x0146, .document, sane: .untested),
        .init("DS-510", 0x014C, .document, sane: .good), .init("DS-560", 0x014D, .document, sane: .untested), .init("DS-40", 0x0150, .document, sane: .untested),
        .init("DS-760", 0x0152, .document, sane: .untested), .init("DS-860", 0x0152, .document, sane: .untested), .init("DS-520", 0x0154, .document, sane: .untested),
        .init("DS-410", 0x0165, .document),
        .init("ES-50", 0x016C, .document, blockSize: small), .init("DS-70", 0x0160, .document, blockSize: small),
        .init("ES-55R", 0x016D, .document, blockSize: small), .init("ES-60W", 0x016E, .document, blockSize: small),
        .init("DS-80W", 0x0166, .document, blockSize: small), .init("ES-65WR", 0x016F, .document, blockSize: small),
        .init("ES-60WW", 0x016E, .document, blockSize: small), .init("ES-60WB", 0x016E, .document, blockSize: small),
        .init("DS-1630", 0x015C, .document, backSideUpsideDown: true),
        .init("DS-1610", 0x015D, .document, backSideUpsideDown: true),
        .init("DS-1660W", 0x015E, .document, backSideUpsideDown: true),
        .init("DS-310", 0x0159, .document), .init("ES-200", 0x0159, .document), .init("DS-320", 0x0162, .document),
        .init("DS-360W", 0x015A, .document), .init("ES-300W", 0x015A, .document), .init("ES-300WR", 0x0177, .document),
        .init("ES-400II", 0x0181, .document), .init("DS-535II", 0x0183, .document), .init("DS-531", 0x0184, .document),
        .init("DS-530II", 0x0182, .document), .init("ES-500WII", 0x0185, .document), .init("DS-571W", 0x0188, .document),
        .init("DS-575WII", 0x0187, .document), .init("DS-570WII", 0x0186, .document), .init("ES-580W", 0x017F, .document),
        .init("DS-535", 0x0167, .document), .init("DS-535H", 0x017A, .document), .init("ES-400", 0x0156, .document),
        .init("DS-530", 0x0155, .document), .init("DS-570W", 0x0157, .document), .init("ES-500W", 0x0157, .document),
        .init("DS-575W", 0x0169, .document), .init("ES-500WR", 0x0176, .document),
        .init("ES-C220", 0x0193, .document), .init("DS-C330", 0x018F, .document), .init("DS-C490", 0x0191, .document),
        .init("DS-1730", 0x0198, .document, fixedColor: true), .init("DS-530X", 0x01A0, .document), .init("DS-530III", 0x01A1, .document),
        .init("ES-550W", 0x01A2, .document), .init("DS-785W", 0x01A3, .document), .init("ES-590W", 0x01A4, .document),
        .init("DS-787W", 0x01A6, .document),
    ]

    private static let receiptScanners: [ScannerModel] = [
        .init("RR-60", 0x018C, .receipt), .init("RR-70W", 0x018B, .receipt), .init("RR-600W", 0x0180, .receipt),
        .init("RR-620W", 0x01A5, .receipt),
    ]

    private static let allInOnes: [ScannerModel] = [
        .init("PX-M7050 Series", 0x08BC, .allInOne, sane: .untested), .init("WF-8510 Series", 0x08BC, .allInOne, sane: .untested),
        .init("WF-8590 Series", 0x08BC, .allInOne, sane: .untested), .init("PX-M7050FX Series", 0x08CC, .allInOne, sane: .untested),
        .init("WF-R8590 Series", 0x08CC, .allInOne, sane: .untested),
        .init("EW-052A Series", 0x114E, .allInOne), .init("XP-2100 Series", 0x114E, .allInOne),
        .init("ET-2700 Series", 0x1135, .allInOne), .init("L4150 Series", 0x1135, .allInOne),
        .init("ET-M2140 Series", 0x114A, .allInOne), .init("M2140 Series", 0x114A, .allInOne),
        .init("ET-M3140 Series", 0x114F, .allInOne), .init("M3140 Series", 0x114F, .allInOne),
        .init("L3150 Series", 0x1143, .allInOne), .init("ET-2710 Series", 0x1143, .allInOne),
        .init("ET-2800 Series", 0x1187, .allInOne), .init("ET-2810 Series", 0x118A, .allInOne),
        .init("L3250 Series", 0x118A, .allInOne), .init("XP-2150 Series", 0x119B, .allInOne),
        .init("XP-2200 Series", 0x11B1, .allInOne),
    ]

    /// The model with this name (Bonjour's TXT `mdl`), if it is listed.
    public static func named(_ name: String) -> ScannerModel? {
        all.first { $0.name == name }
    }

    /// The models that report this `INFO` `#PRD`. One model, except all-in-ones that share a USB ID.
    public static func reporting(productName: String) -> [ScannerModel] {
        all.filter { $0.productName == productName }
    }

    /// The models with this USB product ID.
    public static func withUSBProductID(_ id: Int) -> [ScannerModel] {
        all.filter { $0.usbProductID == id }
    }

    /// Every listed USB product ID once, the FF-680W's first.
    public static let usbProductIDs: [Int] = all.reduce(into: [Int]()) { ids, model in
        if !ids.contains(model.usbProductID) { ids.append(model.usbProductID) }
    }

    /// For people, when the model hasn't been tested: what to expect. `nil` for a tested model.
    public var untestedNotice: String? {
        guard !isTested else { return nil }
        if kind == .allInOne {
            return "This Epson printer (\(productName)) is untested. Scanning may fail."
        }
        return "The \(name) has not been tested with this package. Scanning may fail."
    }
}

extension ScannerInfo {
    /// The listed model this scanner reports (`#PRD`), or `nil`. All-in-ones that share a USB ID report the same
    /// `#PRD`; this is then the first of them in ``ScannerModel/all``.
    public var model: ScannerModel? {
        productName.flatMap { ScannerModel.reporting(productName: $0).first }
    }

    /// Whether `INFO` lists a document feeder (`#ADF`).
    public var hasDocumentFeeder: Bool { !fields["ADF"].isEmpty }

    /// Whether `INFO` lists a flatbed (`#FB `). Scan from it with ``ScanSettings/glass``.
    public var hasGlass: Bool { !fields["FB "].isEmpty }
}

import Foundation

/// The scanner's `INFO` reply.
public struct ScannerInfo: Hashable, Sendable {
    public let fields: ESCI2Fields
    public init(fields: ESCI2Fields) { self.fields = fields }

    /// Model name, such as `FF-680W` (`#PRD`).
    public var productName: String? { fields.string("PRD") }
    /// Firmware version (`#PRV`).
    public var firmwareVersion: String? { fields.string("PRV") }
    /// Serial number (`#S/N`). Treat it as personal data: don't log or publish it.
    public var serialNumber: String? { fields.string("S/N") }
    /// Optical resolution of the feeder (`#ADF RESO`).
    public var opticalResolution: Int? { fields.values("ADF", named: "RESO")?.first?.integerValue }
    /// Whether the feeder scans both sides in one pass (`#ADF DPLX 1SCN`).
    public var supportsSinglePassDuplex: Bool { fields.values("ADF", named: "DPLX") == [.word("1SCN")] }
}

/// The scanner's `STAT` reply.
public struct ScannerStatus: Hashable, Sendable, CustomStringConvertible {
    /// The `STAT` body's fields (`#ERR`).
    public let fields: ESCI2Fields
    /// The reply header's fields, where the scanner puts `#nrd` (not ready).
    public let headerFields: ESCI2Fields
    public init(fields: ESCI2Fields, headerFields: ESCI2Fields = ESCI2Fields()) {
        self.fields = fields
        self.headerFields = headerFields
    }

    /// Every `#ERR` entry, such as `[ADF , PE  ]`.
    public var errors: [[ESCI2Value]] { fields["ERR"] }
    /// The `#nrd` reason when the scanner says it isn't ready, such as `BUSY` (seen on the FF-680W while it
    /// ejected the sheets left in the paper path by an interrupted scan, with no `#ERR`).
    public var notReadyReason: String? {
        guard let values = headerFields.first("nrd") ?? fields.first("nrd") else { return nil }
        let words = values.map { value -> String in
            if case .word(let word) = value { return word.trimmingCharacters(in: .whitespaces) }
            return value.description
        }
        return words.isEmpty ? "" : words.joined(separator: " ")
    }
    /// `#nrdBUSY`: still working (ejecting paper or finishing a job); asking again shortly helps.
    public var isBusy: Bool { notReadyReason == "BUSY" }
    /// No `#ERR` and no `#nrd`: photos are loaded and the scanner can start.
    public var isReady: Bool { errors.isEmpty && notReadyReason == nil }
    /// Whether a scan from `source` can start. On the glass the feeder's own errors (`#ERRADF `: empty, open, jammed)
    /// don't count: a scanner with both says its feeder is empty while a page lies on the glass. SANE doesn't look at
    /// `STAT` at all before a glass scan.
    public func isReady(for source: ScanSettings.Source) -> Bool {
        source == .feeder ? isReady : notReadyReason == nil && errors.allSatisfy { $0.first == .word("ADF ") }
    }
    /// `#ERRADF PE  `: nothing in the feeder.
    public var isFeederEmpty: Bool { errors.contains([.word("ADF "), .word("PE  ")]) }
    /// `#ERRADF PJ  `: paper jam.
    public var isPaperJammed: Bool { errors.contains([.word("ADF "), .word("PJ  ")]) }

    public var description: String {
        if isReady { return "ready" }
        if isBusy, errors.isEmpty { return "busy" }
        if isFeederEmpty { return "feeder empty" }
        if isPaperJammed { return "paper jam" }
        if errors.isEmpty, let reason = notReadyReason { return "not ready " + reason }
        return "error " + fields.description
    }
}

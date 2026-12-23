import Foundation

/// Control-mode INFO and CAPA for the feeder and the glass. Unknown fields remain available in the raw replies.
public struct ScannerCapabilities: Hashable, Sendable {
    public enum Choices: Hashable, Sendable {
        case list([Int])
        case range(ClosedRange<Int>)

        init?(_ values: [ESCI2Value]?) {
            guard var values, !values.isEmpty else { return nil }
            let range = values.first == .word("RANG")
            if range || values.first == .word("LIST") { values.removeFirst() }
            let numbers = values.compactMap(\.integerValue)
            guard !numbers.isEmpty, numbers.count == values.count else { return nil }
            if range {
                guard numbers.count == 2, numbers[0] <= numbers[1] else { return nil }
                self = .range(numbers[0]...numbers[1])
            } else {
                self = .list(numbers)
            }
        }

        public func contains(_ value: Int) -> Bool {
            switch self {
            case .list(let values): values.contains(value)
            case .range(let range): range.contains(value)
            }
        }
    }

    public struct Size: Hashable, Sendable {
        public let widthInches: Double
        public let lengthInches: Double

        init?(_ values: [ESCI2Value]?) {
            guard let values, values.count == 2, let w = values[0].integerValue, let h = values[1].integerValue,
                  w > 0, h > 0 else { return nil }
            widthInches = Double(w) / 100
            lengthInches = Double(h) / 100
        }
    }

    public let info: ScannerInfo
    public let fields: ESCI2Fields

    public init(info: ScannerInfo, fields: ESCI2Fields) {
        self.info = info
        self.fields = fields
    }

    private func words(_ key: String) -> Set<String> {
        Set(fields[key].joined().compactMap { value in
            guard case .word(let word) = value, word != "LIST" else { return nil }
            return word.trimmingCharacters(in: .whitespaces)
        })
    }

    public var feederFlags: Set<String> { words("ADF") }
    public var supportsDuplex: Bool { feederFlags.contains("DPLX") }
    public var imageFormats: Set<String> { words("FMT") }
    public var colorModes: Set<ScanSettings.ColorMode> { Set(words("COL").compactMap(ScanSettings.ColorMode.init)) }
    public var gammas: Set<ScanSettings.Gamma> { Set(words("GMM").compactMap(ScanSettings.Gamma.init)) }
    public var mainResolutions: Choices? { Choices(fields.first("RSM")) }
    public var subResolutions: Choices? { Choices(fields.first("RSS")) }
    public var jpegQuality: Choices? { Choices(fields.first("JPG")) }
    public var cropMargins: Choices? { Choices(fields.first("CRP")) }
    public var minimumSize: Size? { Size(info.fields.values("ADF", named: "AMIN")) }
    public var maximumSize: Size? {
        Size(info.fields.values("ADF", named: "AMAX")) ?? Size(info.fields.values("ADF", named: "AREA"))
    }

    /// The glass (`INFO` `#FB `), or `nil` for a scanner without one.
    public var glassSize: Size? { Size(info.fields.values("FB ", named: "AREA")) }
    /// The resolutions `CAPA` lists for the glass (`#FB RSMS`), if it does. They must also be in
    /// ``mainResolutions`` and ``subResolutions``: see ``supportsGlassResolution(_:)``.
    public var glassResolutions: Choices? { Choices(fields.values("FB ", named: "RSMS")) }

    /// Pixel limits for one image, independent of paper dimensions.
    public var maximumPixels: (width: Int, height: Int)? {
        guard let values = info.fields.first("IMX"), values.count == 2,
              let width = values[0].integerValue, let height = values[1].integerValue,
              width > 0, height > 0 else { return nil }
        return (width, height)
    }

    public func supportsResolution(_ dpi: Int) -> Bool {
        dpi > 0 && mainResolutions?.contains(dpi) == true && subResolutions?.contains(dpi) == true
    }

    public func supportsGlassResolution(_ dpi: Int) -> Bool {
        supportsResolution(dpi) && glassResolutions?.contains(dpi) != false
    }

    /// Validate without sending PARA. The FF-680W retains its measured profile limits.
    public func validate(_ settings: ScanSettings) throws {
        let onGlass = settings.source == .glass
        if onGlass {
            guard info.hasGlass else { throw ScanSettings.ValidationError.unsupportedSetting("FB") }
        } else {
            guard info.hasDocumentFeeder else { throw ScanSettings.ValidationError.unsupportedSetting("ADF") }
        }
        if info.model == .ff680w { return try settings.validate() }
        try settings.validateWireValues()
        guard onGlass ? supportsGlassResolution(settings.resolution) : supportsResolution(settings.resolution) else {
            throw ScanSettings.ValidationError.unsupportedResolution(settings.resolution)
        }
        func require(_ allowed: Bool, _ name: String) throws {
            if !allowed { throw ScanSettings.ValidationError.unsupportedSetting(name) }
        }
        try require(!settings.fastFotoColor, "FF-680W FastFoto colour")
        try require(imageFormats.contains("JPG"), "JPEG")
        try require(colorModes.contains(settings.colorMode), settings.colorMode.rawValue)
        try require(info.model?.hasFixedColor != true || settings.gamma == .standard, "GMM")
        try require(gammas.contains(settings.gamma) || (fields["GMM"].isEmpty && settings.gamma == .standard), "GMM")
        try require(jpegQuality?.contains(settings.jpegQuality) ?? (fields["JPG"].isEmpty && settings.jpegQuality == 90), "JPG")
        if let margin = settings.cropMargin {
            try require(cropMargins?.contains(margin) == true, "CRP margin")
        }
        for flag in settings.requestedFlags { try require(feederFlags.contains(flag), flag) }
        let name = onGlass ? "FB" : "ADF"
        let minimumSize = onGlass ? nil : minimumSize
        guard let maximumSize = onGlass ? glassSize : maximumSize else {
            throw ScanSettings.ValidationError.unsupportedSetting("\(name) size")
        }
        let length = settings.maximumLengthInches
        try require(length >= (minimumSize?.lengthInches ?? 0) && length <= maximumSize.lengthInches, "\(name) length")
        let width = settings.widthInches
        try require(width.isFinite && width > 0 && width >= (minimumSize?.widthInches ?? 0)
                    && width <= maximumSize.widthInches, "\(name) width")
        let dpi = Double(settings.resolution)
        try require(settings.acquisitionWidth(for: self) >= 1 && width * dpi < 65_536, "JPEG width")
        try require(maximumSize.widthInches * dpi < 10_000_000, "ACQ")
        if let maximumPixels {
            try require(Int(width * dpi) <= maximumPixels.width && Int(length * dpi) <= maximumPixels.height, "IMX")
        }
    }
}

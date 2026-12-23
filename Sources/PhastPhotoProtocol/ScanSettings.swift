import Foundation

/// Settings for one scan of the feeder or the glass, encoded as a `PARA` parameter block.
///
/// Both sides of a duplex scan always share these settings: `PARB` answers `#parFAIL` to everything.
public struct ScanSettings: Hashable, Sendable {
    /// FF-680W starting points for either transport. A profile supplies defaults, not a wire token.
    public enum Profile: String, Hashable, Sendable, CaseIterable {
        case photos
        case documents
        case longDocuments = "long-documents"

        /// Lengths from the FF-680W's EXI tables, in inches. Use the next higher
        /// resolution's limit when the requested dpi falls between entries.
        public static func maximumLength(at dpi: Int) -> Double {
            if dpi <= 200 { return 240 }
            if dpi <= 300 { return 215 }
            return 53
        }

        public func defaultLength(at dpi: Int) -> Double {
            switch self {
            case .photos: 15.5
            case .documents: dpi <= 300 ? 36 : 15.5
            case .longDocuments: Self.maximumLength(at: dpi)
            }
        }
    }

    /// Where the scanner reads from.
    public enum Source: String, Hashable, Sendable, CaseIterable {
        /// The document feeder (`#ADF`).
        case feeder
        /// The flatbed (`#FB `): one page, one side, whatever lies on the glass. The FF-680W has none.
        case glass
    }

    public enum ColorMode: String, Hashable, Sendable, CaseIterable {
        /// 24-bit colour (`C024`).
        case color = "C024"
        /// 8-bit greyscale (`M008`).
        case gray = "M008"
        /// Single-channel, 8-bit scans selected at acquisition.
        case red = "R008"
        case green = "G008"
        case blue = "B008"
    }

    public enum Gamma: String, Hashable, Sendable, CaseIterable {
        /// Gamma 1.0 (`UG10`).
        case linear = "UG10"
        /// Gamma 1.8 (`UG18`), the default.
        case standard = "UG18"
    }

    public enum DoubleFeedDetection: Hashable, Sendable, CaseIterable {
        case off
        /// `DFL1`
        case level1
        /// `DFL3`
        case level3
    }

    /// Main and sub-scan resolutions the FF-680W reports in `CAPA`. 600 dpi is the optical maximum.
    public static let supportedResolutions = [50, 75, 100, 150, 200, 240, 300, 360, 400, 600]
    /// The feeder's width; prints are centred in it.
    public static let feederWidthInches = 8.5
    /// The feeder's minimum document width.
    public static let minimumWidthInches = 2.0
    /// Image block size Epson's own engine sends (1 MiB).
    public static let defaultBlockSize = 1 << 20

    /// Start from ``glass`` rather than changing this alone: duplex, hardware crop and deskew, a crop margin and
    /// double-feed detection need the feeder, and a glass scan with any of them on is rejected.
    public var source: Source
    /// Dots per inch, one of ``supportedResolutions``.
    public var resolution: Int
    public var colorMode: ColorMode
    /// Scan both sides in one pass. Photos load face up, so side B is the picture and side A the back of the print.
    /// A single-sided scan reads only side A, the side facing down: load prints face down to get just the pictures.
    public var duplex: Bool
    /// Hardware deskew (`SKEW`). Prints still come through slightly tilted; straighten in software too.
    public var hardwareDeskew: Bool
    public var doubleFeedDetection: DoubleFeedDetection
    /// Hardware crop (`CRP `), sent next to `PEDT` as SANE's epsonds backend does (sane-backends MR 919). On
    /// by default: on FF-680W firmware 18.60 paper-end detection only takes effect with it, and without it every
    /// page runs to ``maximumLengthInches`` (36 in of backing below the print) and a stack stops after the first
    /// print. With it, each page is cut to the paper (an A4 print came back 8.3 x 11.75 in, an 80 mm receipt
    /// 3.1 in wide). The pages then have no backing around them, so don't crop them in software again
    /// (``ScannedPage/hardwareCropped`` tells the pipeline). At 600 dpi on firmware 18.60, a 36-inch request
    /// returned the full feeder width. Setting ``maximumLengthInches`` to 15.5 restored width cropping on USB
    /// and Wi-Fi. Use that setting only when every original fits within that length.
    public var hardwareCrop: Bool
    /// Optional signed #CRP adjustment in scanner units. Positive values leave more margin.
    /// nil omits the adjustment, while zero explicitly requests the neutral setting.
    public var cropMargin: Int?
    public static let cropMarginRange = -20...20
    /// JPEG quality, 1–100.
    public var jpegQuality: Int
    /// Gamma used when ``fastFotoColor`` is off.
    public var gamma: Gamma
    /// Use the FF-680W colour settings captured from Windows FastFoto on both sides. This selects
    /// gamma 1.0 and the captured RGB tables and matrix without changing the stored ``gamma``.
    /// Requires RGB. This does not apply software enhancements or assign an ICC profile.
    public var fastFotoColor: Bool
    public private(set) var profile: Profile?
    private var lengthOverride: Double?
    /// The profile length follows changes to resolution until an explicit length is set.
    /// On the glass this is the length scanned, from the glass's origin.
    public var maximumLengthInches: Double {
        get { lengthOverride ?? profile?.defaultLength(at: resolution) ?? 36 }
        set { lengthOverride = newValue }
    }
    /// Width of the strip read, centred like the feeder; clamped to 2–8.5 in. Narrower sends less data.
    /// On the glass it starts at the glass's origin and is rounded down to a multiple of 8 pixels.
    public var widthInches: Double
    /// Image block size (`#BSZ`). Without it the scanner sends 64 KB blocks, each costing two round trips,
    /// which caps Wi-Fi throughput. `nil` leaves it out.
    public var blockSize: Int?

    public init(
        resolution: Int = 300,
        colorMode: ColorMode = .color,
        duplex: Bool = true,
        hardwareDeskew: Bool = false,
        doubleFeedDetection: DoubleFeedDetection = .off,
        jpegQuality: Int = 90,
        gamma: Gamma = .standard,
        maximumLengthInches: Double = 36,
        widthInches: Double = 8.5,
        blockSize: Int? = ScanSettings.defaultBlockSize,
        hardwareCrop: Bool = true,
        cropMargin: Int? = nil,
        fastFotoColor: Bool = false,
        source: Source = .feeder
    ) {
        self.source = source
        self.resolution = resolution
        self.colorMode = colorMode
        self.duplex = duplex
        self.hardwareDeskew = hardwareDeskew
        self.doubleFeedDetection = doubleFeedDetection
        self.jpegQuality = jpegQuality
        self.gamma = gamma
        self.lengthOverride = maximumLengthInches
        self.fastFotoColor = fastFotoColor
        self.widthInches = widthInches
        self.blockSize = blockSize
        self.hardwareCrop = hardwareCrop
        self.cropMargin = cropMargin
    }

    /// Use the same FF-680W settings for a button press, a direct scan or a watch.
    public init(profile: Profile, resolution: Int? = nil) {
        self.init(resolution: resolution ?? (profile == .photos ? 600 : 300),
                  hardwareDeskew: profile != .longDocuments,
                  doubleFeedDetection: profile == .photos ? .level3 : (profile == .documents ? .level1 : .off))
        self.profile = profile
        self.lengthOverride = nil
    }

    public enum ValidationError: Error, Hashable, Sendable, CustomStringConvertible {
        case unsupportedSetting(String)
        case fastFotoRequiresRGB
        /// This setting (its ESC/I-2 name) needs the document feeder, and the scan is from the glass.
        case feederOnly(String)
        case unsupportedResolution(Int)
        case jpegQualityOutOfRange(Int)
        case lengthOutOfRange(Double)
        case exceedsProfileLimit(inches: Double, resolution: Int)
        case cropMarginOutOfRange(Int)
        case cropMarginRequiresCrop
        /// `length × dpi` exceeds 65535 lines: `#IMX` and the JPEG SOF height are 16-bit.
        case scanTooLong(inches: Double, resolution: Int)

        public var description: String {
            switch self {
            case .unsupportedSetting(let name): "scanner does not advertise the requested setting (\(name))"
            case .feederOnly(let name): "a scan from the glass can't use \(name): it needs the document feeder"
            case .fastFotoRequiresRGB: "FastFoto colour requires an RGB scan"
            case .unsupportedResolution(let dpi): "unsupported resolution \(dpi) dpi"
            case .jpegQualityOutOfRange(let q): "JPEG quality \(q) is outside 1–100"
            case .lengthOutOfRange(let l): "maximum length \(l) in is outside 2–240"
            case .exceedsProfileLimit(let l, let dpi):
                "length \(l) in exceeds the FF-680W limit of \(Profile.maximumLength(at: dpi)) in at \(dpi) dpi"
            case .cropMarginOutOfRange(let margin): "crop margin \(margin) is outside -20…20"
            case .cropMarginRequiresCrop: "a crop margin requires hardware crop"
            case .scanTooLong(let inches, let dpi):
                "\(inches) in at \(dpi) dpi is \(Int(inches * Double(dpi))) lines; the most one page can have is \(ScanSettings.maximumLines)"
            }
        }
    }

    package func validateWireValues() throws {
        if source == .glass, let setting = requestedFlags.first ?? cropMargin.map({ _ in "CRP" }) {
            throw ValidationError.feederOnly(setting)
        }
        if fastFotoColor && colorMode != .color { throw ValidationError.fastFotoRequiresRGB }
        guard (1...9_999_999).contains(resolution) else { throw ValidationError.unsupportedResolution(resolution) }
        guard (1...100).contains(jpegQuality) else { throw ValidationError.jpegQualityOutOfRange(jpegQuality) }
        guard widthInches.isFinite else { throw ValidationError.unsupportedSetting("ADF width") }
        let lines = maximumLengthInches * Double(resolution)
        guard lines.isFinite, lines >= 1, lines < 65_536 else { throw ValidationError.unsupportedSetting("JPEG height") }
        if let blockSize, !(1...9_999_999).contains(blockSize) { throw ValidationError.unsupportedSetting("BSZ") }
        if let cropMargin {
            guard hardwareCrop else { throw ValidationError.cropMarginRequiresCrop }
            guard (-999_999...9_999_999).contains(cropMargin) else { throw ValidationError.cropMarginOutOfRange(cropMargin) }
        }
    }

    /// Validate against the FF-680W. For other feeders use ScannerCapabilities.validate(_:).
    public func validate() throws {
        guard source == .feeder else { throw ValidationError.unsupportedSetting("FB") }
        guard Self.supportedResolutions.contains(resolution) else { throw ValidationError.unsupportedResolution(resolution) }
        guard (1 ... 100).contains(jpegQuality) else { throw ValidationError.jpegQualityOutOfRange(jpegQuality) }
        guard (2 ... 240).contains(maximumLengthInches) else { throw ValidationError.lengthOutOfRange(maximumLengthInches) }
        if profile != nil, maximumLengthInches > Profile.maximumLength(at: resolution) {
            throw ValidationError.exceedsProfileLimit(inches: maximumLengthInches, resolution: resolution)
        }
        if let cropMargin {
            guard hardwareCrop else { throw ValidationError.cropMarginRequiresCrop }
            guard Self.cropMarginRange.contains(cropMargin) else { throw ValidationError.cropMarginOutOfRange(cropMargin) }
        }
        guard Int(maximumLengthInches * Double(resolution)) <= Self.maximumLines else {
            throw ValidationError.scanTooLong(inches: maximumLengthInches, resolution: resolution)
        }
        try validateWireValues()
    }

    /// The most lines one page can have: `#IMX` and the JPEG SOF height are 16-bit.
    public static let maximumLines = 65535

    /// Face-up photos, 600 dpi, 24-bit RGB, duplex, hardware crop and deskew, double-feed level 3.
    /// Use for stacks where every print is at most 15.5 inches long.
    public static let photo = ScanSettings(profile: .photos)

    /// Face-down documents, 300 dpi, 24-bit RGB, duplex, hardware crop and deskew, double-feed level 1.
    /// Use for stacks where every sheet is at most 36 inches long.
    public static let document = ScanSettings(profile: .documents)

    /// The flatbed, 300 dpi, 24-bit RGB, 8.5 x 11.7 inches (the ET-2710's glass, which takes A4). Check the size
    /// against ``ScannerCapabilities/glassSize``. **No glass scan has been tried on hardware.**
    public static let glass = ScanSettings(duplex: false, maximumLengthInches: 11.7, hardwareCrop: false, source: .glass)

    /// The same settings as ``photo``.
    public static var photoDefaults: ScanSettings { .photo }

    /// The same settings as ``document``.
    public static var documentDefaults: ScanSettings { .document }

    /// One long original at a time. Keep CRP with PEDT for paper-end detection on firmware 18.60.
    public static var longDocumentDefaults: ScanSettings { ScanSettings(profile: .longDocuments) }

    /// These settings with `duplex` set for `mode` (`app.py:630`). The glass has one side whatever the mode.
    public func with(sideMode mode: SideMode) -> ScanSettings {
        var copy = self
        copy.duplex = mode.duplex && source == .feeder
        return copy
    }

    /// Scan width in pixels, clamped to the feeder's 2–8.5 in.
    public static func acquisitionWidth(widthInches: Double, resolution: Int) -> Int {
        Int(max(minimumWidthInches, min(feederWidthInches, widthInches)) * Double(resolution))
    }

    /// The scan width these settings request, in pixels.
    public var acquisitionWidth: Int { Self.acquisitionWidth(widthInches: widthInches, resolution: resolution) }

    /// Whether a page `width` pixels wide was cut to the paper by ``hardwareCrop``. A page as wide as the scan area
    /// may still have backing, as with a 36-inch request at 600 dpi on firmware 18.60.
    public func isCut(width: Int) -> Bool { hardwareCrop && width < acquisitionWidth }

    /// Whether a saved page `width` pixels wide is the feeder's full 8.5 in at a supported resolution, so it was
    /// not cut to the paper (for raw files, whose resolution isn't recorded). No 6x4 or smaller print is that wide.
    public static func isFullFeederWidth(_ width: Int) -> Bool {
        supportedResolutions.contains { Int(feederWidthInches * Double($0)) == width }
    }

    /// The `#ADF` flags: `DPLX`, `PEDT` (stop at the end of the paper), `SKEW`, `DFL1`/`DFL3`, and `CRP ` with
    /// ``hardwareCrop``, in SANE's order (`DPLX`, `SKEW`, `CRP `, `PEDT`).
    var requestedFlags: [String] { flags(paperEnd: false) }

    private func flags(paperEnd: Bool) -> [String] {
        var flags = duplex ? ["DPLX"] : []
        if paperEnd && !hardwareCrop { flags.append("PEDT") }
        if hardwareDeskew { flags.append("SKEW") }
        if hardwareCrop { flags.append("CRP") }
        if paperEnd && hardwareCrop { flags.append("PEDT") }
        switch doubleFeedDetection {
        case .off: break
        case .level1: flags.append("DFL1")
        case .level3: flags.append("DFL3")
        }
        return flags
    }

    public var feederFlags: String { encodedFlags(paperEnd: true) }

    private func encodedFlags(paperEnd: Bool) -> String {
        flags(paperEnd: paperEnd).map { $0.padding(toLength: 4, withPad: " ", startingAt: 0) }.joined()
    }

    package func acquisitionWidth(for capabilities: ScannerCapabilities?) -> Int {
        guard capabilities != nil else { return acquisitionWidth }
        let width = Int(widthInches * Double(resolution))
        return source == .glass ? width & ~7 : width  // SANE never asks for another width
    }

    /// FF-680W parameter block. The session supplies the connected feeder's geometry for other models.
    public func parameterBlock(includingBlockSize: Bool = true) -> Data {
        parameterBlock(for: nil, includingBlockSize: includingBlockSize)
    }

    package func parameterBlock(for capabilities: ScannerCapabilities?, includingBlockSize: Bool = true) -> Data {
        let dpi = Double(resolution)
        let width = acquisitionWidth(for: capabilities)
        let length = Int(maximumLengthInches * dpi)
        let onGlass = source == .glass
        let fullWidth = (onGlass ? capabilities?.glassSize : capabilities?.maximumSize)?.widthInches ?? Self.feederWidthInches
        let spare = Int(fullWidth * dpi) - width
        let left: Int
        switch capabilities?.info.fields.values(onGlass ? "FB " : "ADF", named: "ALGN")?.first {
        case .word("LEFT"): left = 0
        case .word("RIGT"), .word("RGHT"): left = spare
        case nil where onGlass: left = 0
        default: left = spare / 2
        }
        let feederFlags = encodedFlags(paperEnd: capabilities?.feederFlags.contains("PEDT") ?? true)

        var p = ESCI2Parameters()
        // #ADF takes its 4-character flags concatenated as one run of bytes; `#FB ` takes none
        var data = Data((onGlass ? "#FB " : "#ADF\(feederFlags)").utf8)
        p.append("COL", .word(colorMode.rawValue))
        p.append("FMT", .word("JPG"))
        if capabilities == nil || capabilities?.jpegQuality != nil { p.append("JPG", .decimal(jpegQuality)) }
        if fastFotoColor {
            Self.appendFastFotoColor(to: &p)
        } else if capabilities == nil || (capabilities?.gammas.isEmpty == false && capabilities?.info.model?.hasFixedColor != true) {
            p.append("GMM", .word(gamma.rawValue))
        }
        // SANE notes that not every model takes the `i` form, and sends `d` up to 999 dpi. The FF-680W's tested
        // block keeps `i`.
        let dpiItem: ESCI2Parameters.Item = capabilities != nil && resolution <= 999 ? .decimal(resolution) : .integer(resolution)
        p.append("RSM", dpiItem)
        p.append("RSS", dpiItem)
        if hardwareCrop, let cropMargin { p.append("CRP", .integer(cropMargin)) }
        p.append("ACQ", .integer(left), .integer(0), .integer(width), .integer(length))
        if includingBlockSize, let blockSize {
            p.append("BSZ", .integer(blockSize))
        }
        data.append(p.data)
        return data
    }

    // FastFoto 2.1.20 on Windows, FF-680W USB capture (docs/PROTOCOL.md). Each table maps
    // one input byte to an output byte. The UM08 matrix is identity, with 0x20 for unity.
    private static func appendFastFotoColor(to p: inout ESCI2Parameters) {
        let red = Data((0...255).map { UInt8((15...208).contains($0) ? $0 + 1 : $0) })
        let greenBlue = Data((0...255).map { UInt8((53...142).contains($0) ? $0 - 1 : $0) })
        p.append("GMM", .word(Gamma.linear.rawValue))
        p.append("GMT", .word("RED"), .string(red))
        p.append("GMT", .word("GRN"), .string(greenBlue))
        p.append("GMT", .word("BLU"), .string(greenBlue))
        p.append("CMX", .word("UM08"), .string(Data([32, 0, 0, 0, 32, 0, 0, 0, 32])))
    }
}

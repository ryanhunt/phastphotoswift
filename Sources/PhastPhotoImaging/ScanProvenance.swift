import Foundation
import ImageIO

/// Where and how a scan was made: scanner, firmware, time, resolution, colour, side. Opt-in: nothing in the
/// package writes it unless you ask (`phastphoto scan --metadata`, or ``write(to:)`` from your app).
///
/// Written into image files as standard tags, so Photos, Lightroom, `exiftool` and Finder's Get Info show it:
///
/// | field | tag |
/// |---|---|
/// | make, model | TIFF `Make`, `Model` |
/// | software | TIFF `Software`, XMP `xmp:CreatorTool` |
/// | scanned at | TIFF `DateTime`, EXIF `DateTimeDigitized` + `OffsetTimeDigitized`, XMP `xmp:CreateDate` |
/// | resolution | TIFF `XResolution`, `YResolution`, `ResolutionUnit` (inches) |
/// | dimensions | EXIF `PixelXDimension`, `PixelYDimension`, read from the image itself |
/// | firmware | XMP `aux:Firmware` (Adobe's camera namespace) |
/// | serial number | EXIF `BodySerialNumber`, only when set (it identifies the scanner: leave it out to share) |
/// | everything | EXIF `UserComment`, one readable line (``summary(width:height:)``) |
///
/// EXIF `DateTimeOriginal` is **not** written: for a scanned print it is when the photo was taken (see
/// ``PhotoMetadata/date``), and Photos sorts by it. The scan time goes in the "digitized" date, which is what
/// that tag is for.
///
/// Fields left `nil` are not written, and every tag already in the file that this does not set is kept. The
/// compressed image data is copied, not re-encoded. ImageIO's TIFF writer drops `OffsetTime*` and `UserComment`
/// (the rest is kept); in a PNG it rewrites `xmp:CreateDate` from `DateTimeDigitized`, without the offset.
///
/// For PDFs, see ``pdfDocumentInfo`` and ``writePDF(to:title:)``.
public struct ScanProvenance: Equatable, Sendable {
    /// Scanner maker, such as `Epson`.
    public var make: String?
    /// Scanner model, such as `FF-680W`.
    public var model: String?
    public var firmwareVersion: String?
    /// The scanner's serial number. Personal data: set it only when the user asked for it.
    public var serialNumber: String?
    /// When the side was scanned.
    public var scannedAt: Date?
    /// The time zone `scannedAt` is shown in (EXIF dates are local time plus an offset).
    public var timeZone: TimeZone
    /// Scan resolution in dots per inch.
    public var resolution: Int?
    /// `color` or `gray`, as people read it.
    public var colorMode: String?
    /// Which side of the print, such as `picture` or `back`.
    public var side: String?
    /// The program that made the file, such as `phastphoto 1.0`.
    public var software: String?

    public init(make: String? = nil, model: String? = nil, firmwareVersion: String? = nil, serialNumber: String? = nil,
                scannedAt: Date? = nil, timeZone: TimeZone = .current, resolution: Int? = nil,
                colorMode: String? = nil, side: String? = nil, software: String? = nil) {
        self.make = make
        self.model = model
        self.firmwareVersion = firmwareVersion
        self.serialNumber = serialNumber
        self.scannedAt = scannedAt
        self.timeZone = timeZone
        self.resolution = resolution
        self.colorMode = colorMode
        self.side = side
        self.software = software
    }

    /// The scanner as people name it: `Epson FF-680W (firmware 18.60)`, or nil when neither make nor model is known.
    public var scannerDescription: String? {
        let name = [make, model].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        guard !name.isEmpty else { return nil }
        return firmwareVersion.map { "\(name) (firmware \($0))" } ?? name
    }

    /// One readable line with every known field: `Scanned on Epson FF-680W (firmware 18.60), 2026-11-30
    /// 10:15:00 +11:00, 600 dpi, color, picture side, 3600 x 2400 px, by phastphoto`.
    public func summary(width: Int? = nil, height: Int? = nil) -> String {
        var parts: [String] = []
        parts.append(scannerDescription.map { "Scanned on \($0)" } ?? "Scanned")
        if let scannedAt { parts.append(Self.readableDate(scannedAt, timeZone)) }
        if let resolution { parts.append("\(resolution) dpi") }
        if let colorMode { parts.append(colorMode) }
        if let side { parts.append("\(side) side") }
        if let width, let height, width > 0, height > 0 { parts.append("\(width) x \(height) px") }
        if let software { parts.append("by \(software)") }
        return parts.joined(separator: ", ")
    }

    // MARK: Images

    /// Returns `data` (JPEG, PNG, TIFF or HEIC) with the provenance written in, everything else untouched.
    public func write(to data: Data) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 else {
            throw PhotoMetadataError.unreadableImage
        }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue
        let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue

        let patch = CGImageMetadataCreateMutable()
        func set(_ path: String, _ value: String?) {
            guard let value, !value.isEmpty else { return }
            CGImageMetadataSetValueWithPath(patch, nil, path as CFString, value as CFString)
        }
        set("tiff:Make", make)
        set("tiff:Model", model)
        set("tiff:Software", software)
        set("xmp:CreatorTool", software)
        if let resolution, resolution > 0 {
            set("tiff:XResolution", String(resolution))
            set("tiff:YResolution", String(resolution))
            set("tiff:ResolutionUnit", "2")
        }
        if let scannedAt {
            set("tiff:DateTime", Self.exifDate(scannedAt, timeZone))
            set("exif:DateTimeDigitized", Self.exifDate(scannedAt, timeZone))
            set("exif:OffsetTimeDigitized", Self.offset(scannedAt, timeZone))
            set("exif:OffsetTime", Self.offset(scannedAt, timeZone))
            set("xmp:CreateDate", Self.isoDate(scannedAt, timeZone))
        }
        if let width, let height {
            set("exif:PixelXDimension", String(width))
            set("exif:PixelYDimension", String(height))
        }
        set("exifEX:BodySerialNumber", serialNumber)
        if let firmwareVersion, !firmwareVersion.isEmpty {
            Self.registerAux(patch)
            set("aux:Firmware", firmwareVersion)
        }
        set("exif:UserComment", summary(width: width, height: height))
        return try PhotoMetadata.rewrite(source, merging: patch)
    }

    /// Writes the provenance into the image file in place (atomically).
    public func write(toFileAt url: URL) throws {
        try write(to: Data(contentsOf: url)).write(to: url, options: .atomic)
    }

    /// The provenance a file already carries (as ``write(to:)`` wrote it, or a camera or other scanner app),
    /// or nil when it has no make, model or digitized date. Colour mode and side are not stored on their own
    /// and come back nil.
    public static func read(from data: Data) -> ScanProvenance? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 else {
            return nil
        }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        func text(_ value: Any?) -> String? { (value as? String).flatMap { $0.isEmpty ? nil : $0 } }

        var provenance = ScanProvenance(make: text(tiff[kCGImagePropertyTIFFMake]), model: text(tiff[kCGImagePropertyTIFFModel]),
                                        serialNumber: text(exif[kCGImagePropertyExifBodySerialNumber]),
                                        software: text(tiff[kCGImagePropertyTIFFSoftware]))
        if let offset = text(exif[kCGImagePropertyExifOffsetTimeDigitized]), let zone = timeZone(offset: offset) {
            provenance.timeZone = zone
        }
        if let digitized = text(exif[kCGImagePropertyExifDateTimeDigitized]) {
            provenance.scannedAt = formatter("yyyy:MM:dd HH:mm:ss", provenance.timeZone).date(from: digitized)
        }
        if let dpi = (tiff[kCGImagePropertyTIFFXResolution] as? NSNumber)?.intValue,
           (tiff[kCGImagePropertyTIFFResolutionUnit] as? NSNumber)?.intValue == 2, dpi > 72 {  // 72 is ImageIO's default
            provenance.resolution = dpi
        }
        if let xmp = CGImageSourceCopyMetadataAtIndex(source, 0, nil), let copy = CGImageMetadataCreateMutableCopy(xmp) {
            registerAux(copy)
            provenance.firmwareVersion = text(CGImageMetadataCopyStringValueWithPath(copy, nil, "aux:Firmware" as CFString))
        }
        guard provenance.make != nil || provenance.model != nil || provenance.scannedAt != nil else { return nil }
        return provenance
    }

    static func registerAux(_ metadata: CGMutableImageMetadata) {
        CGImageMetadataRegisterNamespaceForPrefix(metadata, "http://ns.adobe.com/exif/1.0/aux/" as CFString, "aux" as CFString, nil)
    }

    /// `+11:00` / `-05:30` → a fixed-offset time zone.
    static func timeZone(offset: String) -> TimeZone? {
        let parts = offset.dropFirst().split(separator: ":").compactMap { Int($0) }
        guard let sign = offset.first, sign == "+" || sign == "-", parts.count == 2 else { return nil }
        return TimeZone(secondsFromGMT: (sign == "-" ? -1 : 1) * (parts[0] * 3600 + parts[1] * 60))
    }

    // MARK: Dates

    static func formatter(_ format: String, _ timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = format
        return formatter
    }

    /// `2026:11:30 10:15:00`, local time in `timeZone`.
    static func exifDate(_ date: Date, _ timeZone: TimeZone) -> String {
        formatter("yyyy:MM:dd HH:mm:ss", timeZone).string(from: date)
    }

    /// `+11:00`.
    static func offset(_ date: Date, _ timeZone: TimeZone) -> String {
        formatter("xxx", timeZone).string(from: date)
    }

    /// `2026-11-30T10:15:00+11:00`.
    static func isoDate(_ date: Date, _ timeZone: TimeZone) -> String {
        formatter("yyyy-MM-dd'T'HH:mm:ssxxx", timeZone).string(from: date)
    }

    static func readableDate(_ date: Date, _ timeZone: TimeZone) -> String {
        formatter("yyyy-MM-dd HH:mm:ss xxx", timeZone).string(from: date)
    }
}

import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Failures of ``ScanProvenance/write(to:removingSerialNumber:)`` beyond an unreadable image.
public enum ScanProvenanceError: Error, Equatable, Sendable {
    /// ImageIO can't add these tags to this format without losing most of them (HEIC: a metadata copy keeps
    /// almost nothing, checked on macOS 27.2). The type identifier is given.
    case unsupportedFormat(String)
}

/// Where and how a scan was made: scanner, firmware, time, resolution, colour, side. Opt-in: nothing in the
/// package writes it unless you ask (`phastphoto scan --metadata`, or ``write(to:)`` from your app).
///
/// Written into image files as standard tags, so Photos, Lightroom, `exiftool` and Finder's Get Info show it:
///
/// | field | tag |
/// |---|---|
/// | make, model | TIFF `Make`, `Model` |
/// | software | TIFF `Software`, XMP `xmp:CreatorTool` |
/// | scanned at | TIFF `DateTime`, EXIF `DateTimeDigitized` + `OffsetTimeDigitized`, XMP `xmp:CreateDate`, `xmp:ModifyDate` |
/// | resolution | TIFF `XResolution`, `YResolution`, `ResolutionUnit` (inches) |
/// | dimensions | EXIF `PixelXDimension`, `PixelYDimension`, read from the image itself |
/// | firmware | XMP `aux:Firmware` (Adobe's camera namespace) |
/// | serial number | EXIF `BodySerialNumber`, only when set (it identifies the scanner: leave it out to share, as ``PrintPipeline`` does) |
/// | everything | EXIF `UserComment`, one readable line (``summary(width:height:)``) |
///
/// EXIF `DateTimeOriginal` is **not** written unless ``marksScanAsOriginal`` is set: for a scanned print it is when
/// the photo was taken (see ``PhotoMetadata/date``), and Photos sorts by it. The scan time goes in the "digitized"
/// date, which is what that tag is for. A photo date the file already has is never replaced.
///
/// The same shape as `ScanProvenance` in scansnipswift (field names, tags, PDF keys), so files from either read
/// the same. Differences: that one marks the scan as the original by default and writes the summary to
/// `dc:description`; here a print's description is what is written on its back (``PhotoMetadata``).
///
/// Fields left `nil` are not written, and every tag already in the file that this does not set is kept. The
/// compressed image data is copied, not re-encoded, so the pixels are the scanner's, but the file is no longer
/// byte for byte what the scanner sent.
///
/// Formats: JPEG and PNG keep everything. ImageIO's TIFF writer drops `OffsetTime*` and `UserComment` (the rest
/// is kept); in a PNG it rewrites `xmp:CreateDate` from `DateTimeDigitized`, without the offset. A PNG's own photo
/// date (EXIF `DateTimeOriginal`, XMP `photoshop:DateCreated`) is restated, since ImageIO's PNG copy dropped it.
/// Removing a serial number (``removingSerialNumber(from:)``) from a TIFF re-encodes it (lossless, pixels unchanged;
/// the compression may change):
/// ImageIO's TIFF copy kept the EXIF tag whatever metadata it was given. JPEG and PNG are never re-encoded.
/// ImageIO's PNG metadata copies are lossy in places beyond this type: after a ``PhotoMetadata`` write to a PNG,
/// iOS had dropped TIFF `Model` and macOS an EXIF `BodySerialNumber` (macOS and iOS 27.2). JPEG is the reliable
/// format for metadata. HEIC and other
/// formats are refused (``ScanProvenanceError/unsupportedFormat(_:)``): ImageIO keeps almost none of the tags.
/// `UserComment` is ASCII, so the summary is transliterated (`ü` → `u`).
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
    /// `color` or `gray`, as people read it. ``read(from:)`` takes it from the image's colour model.
    public var colorMode: String?
    /// Which side of the print, such as `picture` or `back`.
    public var side: String?
    /// The program that made the file, such as `phastphoto 1.0`.
    public var software: String?
    /// The side's size in pixels, for the summary when no image is at hand (a PDF page). Image files are stamped
    /// with their own size, whatever is set here.
    public var pixelWidth: Int?
    public var pixelHeight: Int?
    /// The print in the scan, counting from 1; a print's two sides share it.
    public var sheetNumber: Int?
    /// The side in the scan, counting from 1.
    public var pageNumber: Int?
    /// Also write the scan time as the photo date (EXIF `DateTimeOriginal`, XMP `photoshop:DateCreated`), in a file
    /// that has none. False by default: for a print the photo date is when the picture was taken, and Photos sorts
    /// by it. Set it for documents, where the scan is the original (scansnipswift's default).
    public var marksScanAsOriginal: Bool

    public init(make: String? = nil, model: String? = nil, firmwareVersion: String? = nil, serialNumber: String? = nil,
                scannedAt: Date? = nil, timeZone: TimeZone = .current, resolution: Int? = nil,
                colorMode: String? = nil, side: String? = nil, software: String? = nil,
                pixelWidth: Int? = nil, pixelHeight: Int? = nil, sheetNumber: Int? = nil, pageNumber: Int? = nil,
                marksScanAsOriginal: Bool = false) {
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
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.sheetNumber = sheetNumber
        self.pageNumber = pageNumber
        self.marksScanAsOriginal = marksScanAsOriginal
    }

    /// The scanner as people name it: `Epson FF-680W (firmware 18.60)`, or nil when neither make nor model is known.
    public var scannerDescription: String? {
        let name = [make, model].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        guard !name.isEmpty else { return nil }
        guard let firmwareVersion, !firmwareVersion.isEmpty else { return name }
        return "\(name) (firmware \(firmwareVersion))"
    }

    /// One readable line with every known field: `Scanned on Epson FF-680W (firmware 18.60), 2026-11-30
    /// 10:15:00 +11:00, 600 dpi, color, picture side, sheet 2, page 4, 3600 x 2400 px, by phastphoto`. `width` and
    /// `height` default to ``pixelWidth`` and ``pixelHeight``. The serial number is never in it.
    public func summary(width: Int? = nil, height: Int? = nil) -> String {
        var parts: [String] = []
        parts.append(scannerDescription.map { "Scanned on \($0)" } ?? "Scanned")
        if let scannedAt { parts.append(Self.readableDate(scannedAt, timeZone)) }
        if let resolution { parts.append("\(resolution) dpi") }
        if let colorMode, !colorMode.isEmpty { parts.append(colorMode) }
        if let side, !side.isEmpty { parts.append("\(side) side") }
        if let sheetNumber { parts.append("sheet \(sheetNumber)") }
        if let pageNumber { parts.append("page \(pageNumber)") }
        if let width = width ?? pixelWidth, let height = height ?? pixelHeight, width > 0, height > 0 {
            parts.append("\(width) x \(height) px")
        }
        if let software, !software.isEmpty { parts.append("by \(software)") }
        return parts.joined(separator: ", ")
    }

    // MARK: Images

    /// True when no field is set (the time zone and ``marksScanAsOriginal`` alone don't count, and an empty text
    /// is not set): ``write(to:removingSerialNumber:)`` then leaves the file alone.
    public var isEmpty: Bool {
        let texts = [make, model, firmwareVersion, serialNumber, colorMode, side, software]
        let numbers = [resolution, pixelWidth, pixelHeight, sheetNumber, pageNumber]
        return scannedAt == nil && texts.allSatisfy { ($0 ?? "").isEmpty } && numbers.allSatisfy { $0 == nil }
    }

    /// The formats ``write(to:removingSerialNumber:)`` accepts.
    public static let supportedTypes: [UTType] = [.jpeg, .png, .tiff]

    /// Returns `data` (JPEG, PNG or TIFF) with the provenance written in, everything else untouched.
    ///
    /// - Parameter removingSerialNumber: also delete a serial number the file already has (when this provenance
    ///   sets none). A serial on the original otherwise follows its copies. To be sure of a copy you share, use
    ///   ``removingSerialNumber(from:)``, which reads the result back.
    public func write(to data: Data, removingSerialNumber: Bool = false) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              let type = CGImageSourceGetType(source) as String? else {
            throw PhotoMetadataError.unreadableImage
        }
        guard Self.supportedTypes.contains(where: { $0.identifier == type }) else {
            throw ScanProvenanceError.unsupportedFormat(type)
        }
        let existing = CGImageSourceCopyMetadataAtIndex(source, 0, nil)
        let withSerial = removingSerialNumber && serialNumber == nil ? Self.metadataWithSerialNumber(source) : nil
        let dropSerial = withSerial != nil
        guard !isEmpty || dropSerial else { return data }

        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue
        let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
        let orientation = PhotoMetadata.currentOrientationTag(source)
        // The picture as shown: orientations 5-8 turn it a quarter, swapping width and height.
        let shown = (5...8).contains(orientation) ? (height, width) : (width, height)

        // Removing a tag needs the whole metadata (a merge can only add), so start from a copy of it then.
        let patch = withSerial ?? CGImageMetadataCreateMutable()
        if dropSerial { for tag in Self.serialNumberTags { CGImageMetadataRemoveTagWithPath(patch, nil, tag as CFString) } }
        guard !isEmpty else {
            Self.restatePhotoDate(of: source, existing: existing, into: patch)
            return try Self.rewrite(source, patch, merge: false)
        }
        let hasPhotoDate = ((props[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifDateTimeOriginal] as? String)
            .map { !$0.isEmpty } ?? false
        fill(patch, width: width, height: height, shown: shown, orientation: orientation, original: !hasPhotoDate)
        Self.restatePhotoDate(of: source, existing: existing, into: patch)
        return try Self.rewrite(source, patch, merge: !dropSerial)
    }

    /// Encodes raw pixels with the provenance: adds `image` to `destination` (a JPEG, PNG or TIFF destination you
    /// then finalize) with these tags and your `properties` (compression quality, orientation, ...). For pixels
    /// that never were a file; a file the scanner sent goes through ``write(to:removingSerialNumber:)``, which
    /// does not re-encode. An empty provenance adds the image alone.
    public func addImage(_ image: CGImage, to destination: CGImageDestination, properties: [CFString: Any] = [:]) {
        guard !isEmpty else { return CGImageDestinationAddImage(destination, image, properties as CFDictionary) }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let turned = (5...8).contains(orientation)
        let patch = CGImageMetadataCreateMutable()
        fill(patch, width: image.width, height: image.height,
             shown: turned ? (image.height, image.width) : (image.width, image.height), orientation: orientation, original: true)
        CGImageDestinationAddImageAndMetadata(destination, image, patch, properties as CFDictionary)
    }

    /// Sets this provenance's tags in `patch`. `original`: the image has no photo date of its own, so
    /// ``marksScanAsOriginal`` may write one.
    func fill(_ patch: CGMutableImageMetadata, width: Int?, height: Int?, shown: (Int?, Int?), orientation: Int, original: Bool) {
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
            // ImageIO fills TIFF DateTime from this. Setting DateTime itself instead makes it copy DateTime's EXIF
            // format into xmp:ModifyDate, which isn't valid XMP.
            set("xmp:ModifyDate", Self.isoDate(scannedAt, timeZone))
            set("exif:DateTimeDigitized", Self.exifDate(scannedAt, timeZone))
            set("exif:OffsetTimeDigitized", Self.offset(scannedAt, timeZone))
            set("exif:OffsetTime", Self.offset(scannedAt, timeZone))
            set("xmp:CreateDate", Self.isoDate(scannedAt, timeZone))
            if marksScanAsOriginal, original {
                // by property, not by XMP path: exif:DateTimeOriginal set by path was dropped from a JPEG
                for (key, value) in [(kCGImagePropertyExifDateTimeOriginal, Self.exifDate(scannedAt, timeZone)),
                                     (kCGImagePropertyExifOffsetTimeOriginal, Self.offset(scannedAt, timeZone))] {
                    CGImageMetadataSetValueMatchingImageProperty(patch, kCGImagePropertyExifDictionary, key, value as CFString)
                }
                // ImageIO mirrors DateTimeOriginal into photoshop:DateCreated in EXIF's format; XMP wants ISO 8601
                // (scansnipswift, macOS 27.2, 2026-12-01). Set after DateTimeOriginal, which would overwrite it.
                set("photoshop:DateCreated", Self.isoDate(scannedAt, timeZone))
            }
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
        set("exif:UserComment", Self.ascii(summary(width: shown.0, height: shown.1)))
        // ImageIO drops TIFF tags such as Software and DateTime from a patch with no Make, Model or resolution
        // unless the orientation comes along (as for PhotoMetadata's ImageDescription): restate the file's own.
        set("tiff:Orientation", String(orientation))
    }

    /// Puts the file's own photo date back into `patch`: a PNG copy dropped EXIF `DateTimeOriginal` (with
    /// `OffsetTimeOriginal`) and its XMP twin `photoshop:DateCreated` even from a patch that never touched them
    /// (macOS 27.2). `DateTimeOriginal` goes first: setting it rewrites `photoshop:DateCreated` in EXIF's format.
    static func restatePhotoDate(of source: CGImageSource, existing: CGImageMetadata?, into patch: CGMutableImageMetadata) {
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        for key in [kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifOffsetTimeOriginal] {
            // by property, not by XMP path: exif:DateTimeOriginal set by path was dropped from a JPEG
            if let value = exif[key] as? String, !value.isEmpty {
                CGImageMetadataSetValueMatchingImageProperty(patch, kCGImagePropertyExifDictionary, key, value as CFString)
            }
        }
        if let created = existing.flatMap({ CGImageMetadataCopyStringValueWithPath($0, nil, "photoshop:DateCreated" as CFString) }) {
            CGImageMetadataSetValueWithPath(patch, nil, "photoshop:DateCreated" as CFString, created)
        }
    }

    /// Copies the image without re-encoding: `patch` merged into the file's metadata, or replacing it. A TIFF
    /// replacing its metadata is re-encoded (losslessly) with `patch`: its copy keeps EXIF tags the new metadata
    /// leaves out.
    static func rewrite(_ source: CGImageSource, _ patch: CGImageMetadata, merge: Bool) throws -> Data {
        if merge { return try PhotoMetadata.rewrite(source, merging: patch) }
        guard let type = CGImageSourceGetType(source) else { throw PhotoMetadataError.unreadableImage }
        let out = NSMutableData()
        if type as String == UTType.tiff.identifier {
            guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  let destination = CGImageDestinationCreateWithData(out, type, 1, nil) else { throw PhotoMetadataError.writeFailed }
            // The orientation and resolution in `patch` are ignored here (macOS 27.3): they have to come as properties.
            func number(_ path: String) -> Double? {  // "600" or "600/1"
                let parts = (CGImageMetadataCopyStringValueWithPath(patch, nil, path as CFString) as String?)?
                    .split(separator: "/").compactMap { Double($0) } ?? []
                return parts.count == 2 && parts[1] != 0 ? parts[0] / parts[1] : parts.first
            }
            let toDPI = number("tiff:ResolutionUnit") == 3 ? 2.54 : 1  // 3 is per centimetre
            var props: [CFString: Any] = [:]
            props[kCGImagePropertyOrientation] = number("tiff:Orientation").map { Int($0) }
            props[kCGImagePropertyDPIWidth] = number("tiff:XResolution").map { $0 * toDPI }
            props[kCGImagePropertyDPIHeight] = number("tiff:YResolution").map { $0 * toDPI }
            CGImageDestinationAddImageAndMetadata(destination, image, patch, props as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { throw PhotoMetadataError.writeFailed }
            return out as Data
        }
        guard let destination = CGImageDestinationCreateWithData(out, type, 1, nil),
              CGImageDestinationCopyImageSource(destination, source, [kCGImageDestinationMetadata: patch] as CFDictionary, nil) else {
            throw PhotoMetadataError.writeFailed
        }
        return type as String == UTType.png.identifier ? trimmingXMPChunk(ofPNG: out as Data) : out as Data
    }

    /// EXIF `UserComment` is written as ASCII (ImageIO turns anything else into `?`).
    static func ascii(_ text: String) -> String {
        let latin = text.applyingTransform(StringTransform("Any-Latin; Latin-ASCII"), reverse: false) ?? text
        return String(latin.unicodeScalars.map { $0.isASCII ? Character($0) : "?" })
    }

    /// Writes the provenance into the image file in place (atomically).
    public func write(toFileAt url: URL) throws {
        try write(to: Data(contentsOf: url)).write(to: url, options: .atomic)
    }

    /// The provenance a file already carries (as ``write(to:removingSerialNumber:)`` wrote it, or another
    /// scanner app), or nil when it has no make, model or digitized date. The colour mode comes from the image's
    /// colour model; the side is not stored on its own and comes back nil. `scannedAt` is returned only with
    /// its time zone offset (`OffsetTimeDigitized`): without one the local time can't be placed, and a
    /// re-stamp should leave the file's date alone rather than write this Mac's offset as fact.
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
        if let offset = text(exif[kCGImagePropertyExifOffsetTimeDigitized]), let zone = timeZone(offset: offset),
           let digitized = text(exif[kCGImagePropertyExifDateTimeDigitized]) {
            provenance.timeZone = zone
            provenance.scannedAt = formatter("yyyy:MM:dd HH:mm:ss", zone).date(from: digitized)
        }
        if let dpi = (tiff[kCGImagePropertyTIFFXResolution] as? NSNumber)?.intValue,
           (tiff[kCGImagePropertyTIFFResolutionUnit] as? NSNumber)?.intValue == 2, dpi > 0, dpi != 72 {
            provenance.resolution = dpi  // 72 is ImageIO's default, and not a scan resolution
        }
        let model = props[kCGImagePropertyColorModel] as? String
        if model == kCGImagePropertyColorModelGray as String { provenance.colorMode = "gray" }
        if model == kCGImagePropertyColorModelRGB as String { provenance.colorMode = "color" }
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

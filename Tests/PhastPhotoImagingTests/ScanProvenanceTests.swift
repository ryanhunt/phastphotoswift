import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import Testing
import UniformTypeIdentifiers
@testable import PhastPhotoImaging

@Suite struct ScanProvenanceTests {
    static let sydney = TimeZone(identifier: "Australia/Sydney")!
    // 2026-11-30 10:15:00 +11:00 (daylight saving)
    static let when = Date(timeIntervalSince1970: 1_795_994_100)
    static let full = ScanProvenance(make: "Epson", model: "FF-680W", firmwareVersion: "18.60", scannedAt: when,
                                     timeZone: sydney, resolution: 600, colorMode: "color", side: "picture",
                                     software: "phastphoto")

    static func properties(_ data: Data) -> [CFString: Any] {
        let source = CGImageSourceCreateWithData(data as CFData, nil)!
        return CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as! [CFString: Any]
    }

    static func syntheticPNG(width: Int = 40, height: Int = 24) throws -> Data {
        let image = RGBImage(width: width, height: height) { x, y in RGB(UInt8(x * 6), UInt8(y * 10), 90) }
        let out = NSMutableData()
        let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image.cgImage(), nil)
        #expect(CGImageDestinationFinalize(destination))
        return out as Data
    }

    @Test func summaryLine() {
        #expect(Self.full.summary(width: 3600, height: 2400) ==
                "Scanned on Epson FF-680W (firmware 18.60), 2026-11-30 10:15:00 +11:00, 600 dpi, color, picture side, 3600 x 2400 px, by phastphoto")
        #expect(ScanProvenance().summary() == "Scanned")
        #expect(ScanProvenance(model: "FF-680W").scannerDescription == "FF-680W")
    }

    @Test func sheetPageAndStoredSizeInTheSummary() {
        var provenance = ScanProvenance(model: "FF-680W", side: "back", pixelWidth: 1800, pixelHeight: 1200,
                                        sheetNumber: 2, pageNumber: 3)
        #expect(provenance.summary() == "Scanned on FF-680W, back side, sheet 2, page 3, 1800 x 1200 px")
        #expect(provenance.summary(width: 10, height: 20).hasSuffix("page 3, 10 x 20 px"))  // the image's own size wins
        provenance.firmwareVersion = ""
        provenance.software = ""
        #expect(provenance.summary() == "Scanned on FF-680W, back side, sheet 2, page 3, 1800 x 1200 px")
    }

    @Test func emptyTextsAndFlagsAloneAreEmpty() throws {
        #expect(ScanProvenance(make: "", software: "", marksScanAsOriginal: true).isEmpty)
        #expect(!ScanProvenance(pageNumber: 1).isEmpty)
        let jpeg = try syntheticJPEG()
        #expect(try ScanProvenance(make: "", timeZone: Self.sydney).write(to: jpeg) == jpeg)
    }

    /// Off by default (a print's photo date is when it was taken); on, the scan time is the photo date, in ISO 8601
    /// in XMP, unless the file has a photo date already.
    @Test func marksScanAsOriginalOnlyWhenAskedAndOnlyWithoutAPhotoDate() throws {
        var provenance = Self.full
        provenance.marksScanAsOriginal = true
        let written = try provenance.write(to: try syntheticJPEG())
        #expect(Self.exif(written)[kCGImagePropertyExifDateTimeOriginal] as? String == "2026:11:30 10:15:00")
        #expect(Self.exif(written)[kCGImagePropertyExifOffsetTimeOriginal] as? String == "+11:00")
        let xmp = CGImageSourceCopyMetadataAtIndex(CGImageSourceCreateWithData(written as CFData, nil)!, 0, nil)!
        #expect(CGImageMetadataCopyStringValueWithPath(xmp, nil, "photoshop:DateCreated" as CFString) as String?
                == "2026-11-30T10:15:00+11:00")

        let dated = try syntheticJPEG(properties: [kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "1984:06:01 12:00:00"]])
        #expect(Self.exif(try provenance.write(to: dated))[kCGImagePropertyExifDateTimeOriginal] as? String == "1984:06:01 12:00:00")
    }

    @Test func addImageEncodesRawPixelsWithTheTags() throws {
        let image = RGBImage(width: 30, height: 20) { x, y in RGB(UInt8(x * 8), UInt8(y * 12), 90) }
        let out = NSMutableData()
        let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)!
        Self.full.addImage(image.cgImage(), to: destination, properties: [kCGImagePropertyOrientation: 6])
        #expect(CGImageDestinationFinalize(destination))
        #expect(Self.tiffDict(out as Data)[kCGImagePropertyTIFFModel] as? String == "FF-680W")
        #expect((Self.properties(out as Data)[kCGImagePropertyOrientation] as? NSNumber)?.intValue == 6)
        #expect((Self.exif(out as Data)[kCGImagePropertyExifUserComment] as? String)?.contains("20 x 30 px") == true)  // as shown
        #expect(Self.exif(out as Data)[kCGImagePropertyExifDateTimeDigitized] as? String == "2026:11:30 10:15:00")
    }

    @Test func jpegTagsRoundTrip() throws {
        let original = try syntheticJPEG(width: 48, height: 32)
        let written = try Self.full.write(to: original)
        #expect(scanData(of: written) == scanData(of: original))  // no re-encode

        let props = Self.properties(written)
        let tiff = props[kCGImagePropertyTIFFDictionary] as! [CFString: Any]
        let exif = props[kCGImagePropertyExifDictionary] as! [CFString: Any]
        #expect(tiff[kCGImagePropertyTIFFMake] as? String == "Epson")
        #expect(tiff[kCGImagePropertyTIFFModel] as? String == "FF-680W")
        #expect(tiff[kCGImagePropertyTIFFSoftware] as? String == "phastphoto")
        #expect(tiff[kCGImagePropertyTIFFDateTime] as? String == "2026:11:30 10:15:00")
        #expect((tiff[kCGImagePropertyTIFFXResolution] as? NSNumber)?.intValue == 600)
        #expect(exif[kCGImagePropertyExifDateTimeDigitized] as? String == "2026:11:30 10:15:00")
        #expect(exif[kCGImagePropertyExifOffsetTimeDigitized] as? String == "+11:00")
        #expect(exif[kCGImagePropertyExifDateTimeOriginal] == nil)  // that's when the photo was taken
        #expect((exif[kCGImagePropertyExifPixelXDimension] as? NSNumber)?.intValue == 48)
        #expect((exif[kCGImagePropertyExifPixelYDimension] as? NSNumber)?.intValue == 32)
        #expect(exif[kCGImagePropertyExifBodySerialNumber] == nil)  // not given, not written
        let comment = exif[kCGImagePropertyExifUserComment] as? String
        #expect(comment?.contains("48 x 32 px") == true)
    }

    @Test func keepsPhotoMetadataAndDate() throws {
        let photo = try PhotoMetadata.write(PhotoMetadata(title: "Beach", description: "Kids", date: "1986-07-04"),
                                            to: try syntheticJPEG())
        let written = try Self.full.write(to: photo)
        let read = try PhotoMetadata.read(from: written)
        #expect(read.title == "Beach")
        #expect(read.description == "Kids")
        #expect(read.date == "1986-07-04")
    }

    @Test func serialOnlyWhenGiven() throws {
        var provenance = Self.full
        provenance.serialNumber = "TEST000000"
        let exif = Self.properties(try provenance.write(to: try syntheticJPEG()))[kCGImagePropertyExifDictionary] as! [CFString: Any]
        #expect(exif[kCGImagePropertyExifBodySerialNumber] as? String == "TEST000000")
    }

    @Test func keepsOrientation() throws {
        let rotated = try syntheticJPEG(properties: [kCGImagePropertyOrientation: 6])
        let written = try Self.full.write(to: rotated)
        #expect((Self.properties(written)[kCGImagePropertyOrientation] as? NSNumber)?.intValue == 6)
    }

    @Test func png() throws {
        let written = try Self.full.write(to: try Self.syntheticPNG())
        let props = Self.properties(written)
        let source = CGImageSourceCreateWithData(written as CFData, nil)!
        #expect(CGImageSourceGetType(source) as String? == UTType.png.identifier)
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        #expect(tiff?[kCGImagePropertyTIFFModel] as? String == "FF-680W")
        #expect(exif?[kCGImagePropertyExifDateTimeDigitized] as? String == "2026:11:30 10:15:00")
        #expect((exif?[kCGImagePropertyExifPixelXDimension] as? NSNumber)?.intValue == 40)
        #expect(try RGBImage.decode(written).width == 40)
    }

    @Test func readsBackWhatItWrote() throws {
        var provenance = Self.full
        provenance.serialNumber = "TEST000000"
        let read = try #require(ScanProvenance.read(from: try provenance.write(to: try syntheticJPEG())))
        #expect(read.make == "Epson")
        #expect(read.model == "FF-680W")
        #expect(read.firmwareVersion == "18.60")
        #expect(read.serialNumber == "TEST000000")
        #expect(read.software == "phastphoto")
        #expect(read.resolution == 600)
        #expect(read.scannedAt == Self.when)
        #expect(read.timeZone.secondsFromGMT(for: Self.when) == 11 * 3600)
        #expect(ScanProvenance.read(from: try syntheticJPEG()) == nil)
    }

    @Test func rewriteUpdatesDimensions() throws {
        let raw = try Self.full.write(to: try syntheticJPEG(width: 48, height: 32))
        let cropped = try RGBImage.decode(raw).cropped(x0: 4, y0: 4, x1: 36, y1: 28).jpegData(copyingMetadataFrom: raw)
        let restamped = try #require(ScanProvenance.read(from: cropped)).write(to: cropped)
        let exif = Self.properties(restamped)[kCGImagePropertyExifDictionary] as! [CFString: Any]
        #expect((exif[kCGImagePropertyExifPixelXDimension] as? NSNumber)?.intValue == 32)
        #expect((exif[kCGImagePropertyExifUserComment] as? String)?.contains("32 x 24 px") == true)
        #expect((exif[kCGImagePropertyExifUserComment] as? String)?.contains("FF-680W") == true)
    }

    /// TIFF keeps the scanner, dates and size; ImageIO's TIFF writer drops OffsetTime* and UserComment.
    @Test func tiff() throws {
        let image = RGBImage(width: 20, height: 12, fill: RGB(10, 120, 200))
        let out = NSMutableData()
        let destination = CGImageDestinationCreateWithData(out, UTType.tiff.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image.cgImage(), nil)
        #expect(CGImageDestinationFinalize(destination))
        let props = Self.properties(try Self.full.write(to: out as Data))
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        #expect(tiff?[kCGImagePropertyTIFFModel] as? String == "FF-680W")
        #expect(exif?[kCGImagePropertyExifDateTimeDigitized] as? String == "2026:11:30 10:15:00")
        #expect((exif?[kCGImagePropertyExifPixelXDimension] as? NSNumber)?.intValue == 20)
        #expect(exif?[kCGImagePropertyExifUserComment] == nil)  // ImageIO's limitation, documented
        #expect(exif?[kCGImagePropertyExifOffsetTimeDigitized] == nil)
    }

    static func exif(_ data: Data) -> [CFString: Any] { properties(data)[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:] }
    static func tiffDict(_ data: Data) -> [CFString: Any] { properties(data)[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:] }

    /// Without Make, Model or resolution ImageIO used to drop Software and DateTime.
    @Test func sparseProvenanceKeepsTIFFTags() throws {
        let written = try ScanProvenance(scannedAt: Self.when, timeZone: Self.sydney, software: "phastphoto").write(to: try syntheticJPEG())
        #expect(Self.tiffDict(written)[kCGImagePropertyTIFFSoftware] as? String == "phastphoto")
        #expect(Self.tiffDict(written)[kCGImagePropertyTIFFDateTime] as? String == "2026:11:30 10:15:00")
        let rotated = try ScanProvenance(software: "phastphoto").write(to: try syntheticJPEG(properties: [kCGImagePropertyOrientation: 8]))
        #expect((Self.properties(rotated)[kCGImagePropertyOrientation] as? NSNumber)?.intValue == 8)
    }

    @Test func heicIsRefused() throws {
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.heic.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, RGBImage(width: 64, height: 48, fill: RGB(9, 99, 199)).cgImage(), nil)
        guard CGImageDestinationFinalize(destination) else { return }  // no HEIC encoder here
        #expect(throws: ScanProvenanceError.unsupportedFormat(UTType.heic.identifier)) { try Self.full.write(to: out as Data) }
    }

    @Test func removesACarriedSerialOnRequest() throws {
        var withSerial = Self.full
        withSerial.serialNumber = "TEST000000"
        let photo = try PhotoMetadata.write(PhotoMetadata(title: "Beach", date: "1986-07-04"),
                                            to: try syntheticJPEG(properties: [kCGImagePropertyOrientation: 6]))
        let original = try withSerial.write(to: photo)
        let kept = try ScanProvenance(side: "back").write(to: original)
        #expect(Self.exif(kept)[kCGImagePropertyExifBodySerialNumber] as? String == "TEST000000")  // a merge keeps it
        let stripped = try ScanProvenance(side: "back").write(to: original, removingSerialNumber: true)
        #expect(Self.exif(stripped)[kCGImagePropertyExifBodySerialNumber] == nil)
        #expect(!String(decoding: stripped, as: UTF8.self).contains("TEST000000"))
        #expect(Self.tiffDict(stripped)[kCGImagePropertyTIFFModel] as? String == "FF-680W")
        #expect((Self.properties(stripped)[kCGImagePropertyOrientation] as? NSNumber)?.intValue == 6)
        #expect(try PhotoMetadata.read(from: stripped).title == "Beach")
        #expect(try PhotoMetadata.read(from: stripped).date == "1986-07-04")
        #expect(scanData(of: stripped) == scanData(of: original))
        // Nothing to set and a serial to drop: only the serial goes.
        let onlyDropped = try ScanProvenance().write(to: original, removingSerialNumber: true)
        #expect(Self.exif(onlyDropped)[kCGImagePropertyExifBodySerialNumber] == nil)
        #expect(ScanProvenance.read(from: onlyDropped)?.firmwareVersion == "18.60")
    }

    @Test(arguments: ["America/St_Johns", "Asia/Kolkata", "America/Los_Angeles", "UTC"])
    func offsetsRoundTrip(zone: String) throws {
        let provenance = ScanProvenance(model: "FF-680W", scannedAt: Self.when, timeZone: TimeZone(identifier: zone)!)
        let read = try #require(ScanProvenance.read(from: try provenance.write(to: try syntheticJPEG())))
        #expect(read.scannedAt == Self.when)
        #expect(read.timeZone.secondsFromGMT(for: Self.when) == TimeZone(identifier: zone)!.secondsFromGMT(for: Self.when))
    }

    /// A digitized date with no offset can't be placed, so it isn't returned (a re-stamp leaves it alone).
    @Test func noOffsetNoDate() throws {
        let jpeg = try syntheticJPEG(properties: [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Other"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeDigitized: "2001:02:03 04:05:06"],
        ])
        let read = try #require(ScanProvenance.read(from: jpeg))
        #expect(read.make == "Other")
        #expect(read.scannedAt == nil)
        let restamped = try read.write(to: jpeg)
        #expect(Self.exif(restamped)[kCGImagePropertyExifDateTimeDigitized] as? String == "2001:02:03 04:05:06")
        #expect(Self.exif(restamped)[kCGImagePropertyExifOffsetTimeDigitized] == nil)
    }

    @Test(arguments: [50, 75, 100, 300, 600, 1200])
    func resolutionRoundTrips(dpi: Int) throws {
        let read = ScanProvenance.read(from: try ScanProvenance(model: "FF-680W", resolution: dpi).write(to: try syntheticJPEG()))
        #expect(read?.resolution == dpi)
    }

    @Test func colourModeComesFromTheImage() throws {
        #expect(ScanProvenance.read(from: try ScanProvenance(model: "M").write(to: try syntheticJPEG()))?.colorMode == "color")
        let gray = NSMutableData()
        let context = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 16,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        let destination = CGImageDestinationCreateWithData(gray, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(destination))
        #expect(ScanProvenance.read(from: try ScanProvenance(model: "M").write(to: gray as Data))?.colorMode == "gray")
    }

    @Test func commentIsASCII() throws {
        let written = try ScanProvenance(model: "FF-680W", software: "Fotoübersicht 写真").write(to: try syntheticJPEG())
        let comment = try #require(Self.exif(written)[kCGImagePropertyExifUserComment] as? String)
        #expect(comment.contains("Fotoubersicht"))
        #expect(!comment.contains("?"))
        #expect(Self.tiffDict(written)[kCGImagePropertyTIFFSoftware] as? String == "Fotoübersicht 写真")
    }

    @Test func emptyProvenanceWritesNothing() throws {
        let jpeg = try syntheticJPEG()
        #expect(try ScanProvenance().write(to: jpeg) == jpeg)
        #expect(ScanProvenance().isEmpty)
        #expect(!ScanProvenance(side: "back").isEmpty)
    }

    @Test func commentSizeFollowsOrientation() throws {
        let written = try Self.full.write(to: try syntheticJPEG(width: 48, height: 32, properties: [kCGImagePropertyOrientation: 6]))
        #expect((Self.exif(written)[kCGImagePropertyExifUserComment] as? String)?.contains("32 x 48 px") == true)
        #expect((Self.exif(written)[kCGImagePropertyExifPixelXDimension] as? NSNumber)?.intValue == 48)  // stored pixels
    }

    @Test func xmpModifyDateIsXMP() throws {
        let written = try Self.full.write(to: try syntheticJPEG())
        let xmp = try #require(CGImageSourceCopyMetadataAtIndex(CGImageSourceCreateWithData(written as CFData, nil)!, 0, nil))
        let modify = CGImageMetadataCopyStringValueWithPath(xmp, nil, "xmp:ModifyDate" as CFString) as String?
        #expect(modify?.hasPrefix("2026-11-30T10:15:00") == true)
    }

    @Test func pdfKeepsTheDocumentsOwnFields() throws {
        let pdf = Self.syntheticPDF(info: [kCGPDFContextSubject: "Family letters", kCGPDFContextCreator: "Letter app",
                                           kCGPDFContextKeywords: "family, 1986, Scan" as CFString])
        let attributes = try #require(PDFDocument(data: try Self.full.writePDF(to: pdf))?.documentAttributes)
        #expect(attributes[PDFDocumentAttribute.subjectAttribute] as? String == "Family letters")
        #expect(attributes[PDFDocumentAttribute.creatorAttribute] as? String == "Letter app")
        let keywords = attributes[PDFDocumentAttribute.keywordsAttribute] as? [String]
        #expect(keywords == ["family", "1986", "Scan", "Epson", "FF-680W", "color", "600 dpi"])
        #expect(attributes[PDFDocumentAttribute.titleAttribute] == nil)
    }

    /// A PNG merge copy dropped EXIF DateTimeOriginal and XMP photoshop:DateCreated (the photo's own date) even
    /// though the patch never touched them; JPEG and TIFF kept them. Stamping must leave the date as it was.
    @Test(arguments: [UTType.jpeg, .png, .tiff], [false, true])
    func keepsThePhotosDate(type: UTType, removingSerial: Bool) throws {
        let out = NSMutableData()
        let destination = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, RGBImage(width: 40, height: 30, fill: RGB(9, 99, 199)).cgImage(), nil)
        #expect(CGImageDestinationFinalize(destination))
        var withSerial = Self.full
        withSerial.serialNumber = "TEST000000"
        // The date written into a file with no tags yet, or into one already stamped with a serial to remove.
        let photo = try PhotoMetadata.write(PhotoMetadata(description: "Kids", date: "1986-07-04"),
                                            to: removingSerial ? try withSerial.write(to: out as Data) : out as Data)
        for stamped in [try ScanProvenance(side: "back").write(to: photo, removingSerialNumber: removingSerial),
                        try Self.full.write(to: photo, removingSerialNumber: removingSerial)] {
            #expect(try PhotoMetadata.read(from: stamped).date == "1986-07-04")
            let xmp = try #require(CGImageSourceCopyMetadataAtIndex(CGImageSourceCreateWithData(stamped as CFData, nil)!, 0, nil))
            let created = CGImageMetadataCopyStringValueWithPath(xmp, nil, "photoshop:DateCreated" as CFString) as String?
            #expect(created?.hasPrefix("1986-07-04") == true, "\(created ?? "nil")")
            if removingSerial {
                #expect(Self.exif(stamped)[kCGImagePropertyExifBodySerialNumber] == nil)
                #expect(!String(decoding: stamped, as: UTF8.self).contains("TEST000000"))
                #expect(try RGBImage.decode(stamped).pixels == RGBImage.decode(photo).pixels)  // TIFF: re-encoded losslessly
                // keeps what its input had (a PNG may have lost Model to PhotoMetadata's write on iOS)
                #expect(Self.tiffDict(stamped)[kCGImagePropertyTIFFModel] as? String == Self.tiffDict(photo)[kCGImagePropertyTIFFModel] as? String
                        || Self.tiffDict(stamped)[kCGImagePropertyTIFFModel] as? String == "FF-680W")
            }
        }
    }

    @Test func rejectsNonImages() {
        #expect(throws: PhotoMetadataError.unreadableImage) { try Self.full.write(to: Data("not an image".utf8)) }
    }

    // MARK: PDF

    static func syntheticPDF(info: [CFString: Any] = [:]) -> Data {
        let out = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 288, height: 432)
        let context = CGContext(consumer: CGDataConsumer(data: out)!, mediaBox: &box, info as CFDictionary)!
        context.beginPDFPage(nil)
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 20, y: 20, width: 100, height: 100))
        context.endPDFPage()
        context.closePDF()
        return out as Data
    }

    @Test func pdfDocumentInfo() throws {
        let written = try Self.full.writePDF(to: Self.syntheticPDF(info: [kCGPDFContextAuthor: "Someone"]), title: "Box 3")
        let attributes = try #require(PDFDocument(data: written)?.documentAttributes)
        #expect(attributes[PDFDocumentAttribute.titleAttribute] as? String == "Box 3")
        #expect(attributes[PDFDocumentAttribute.authorAttribute] as? String == "Someone")  // kept
        #expect(attributes[PDFDocumentAttribute.creatorAttribute] as? String == "Epson FF-680W (firmware 18.60)")
        #expect((attributes[PDFDocumentAttribute.subjectAttribute] as? String)?.hasPrefix("Scanned on Epson FF-680W") == true)
        // macOS 26's PDFKit replaces Producer and both dates with its own when it writes (seen on CI, 26.7.2);
        // macOS 27.2 keeps them.
        if #available(macOS 27, iOS 27, *) {
            #expect(attributes[PDFDocumentAttribute.producerAttribute] as? String == "phastphoto")
            let created = attributes[PDFDocumentAttribute.creationDateAttribute] as? Date
            #expect(created.map { abs($0.timeIntervalSince(Self.when)) < 1 } == true)
        }
        let keywords = attributes[PDFDocumentAttribute.keywordsAttribute] as? [String]
        #expect(keywords?.contains("FF-680W") == true)
        #expect(keywords?.contains("600 dpi") == true)
        #expect(PDFDocument(data: written)?.pageCount == 1)
        // Saved as one text string, not an array: read the Info dictionary itself (iOS's PDFKit lays the bytes out
        // differently from macOS's, so don't search them).
        #expect(Self.savedKeywords(written) == "scan, Epson, FF-680W, color, 600 dpi")
    }

    /// The saved Info dictionary's Keywords when it is a text string; nil when missing or another type (an array).
    static func savedKeywords(_ pdf: Data) -> String? {
        guard let document = CGPDFDocument(CGDataProvider(data: pdf as CFData)!), let info = document.info else { return nil }
        var string: CGPDFStringRef?
        guard CGPDFDictionaryGetString(info, "Keywords", &string), let string else { return nil }
        return CGPDFStringCopyTextString(string) as String?
    }

    @Test func pdfLeavesSerialOut() throws {
        var provenance = Self.full
        provenance.serialNumber = "TEST000000"
        let written = try provenance.writePDF(to: Self.syntheticPDF())
        #expect(!String(decoding: written, as: UTF8.self).contains("TEST000000"))
    }

    @Test func coreGraphicsInfo() throws {
        let pdf = Self.syntheticPDF(info: Self.full.cgPDFAuxiliaryInfo(title: "Box 3", width: 3600, height: 2400))
        let attributes = try #require(PDFDocument(data: pdf)?.documentAttributes)
        #expect(attributes[PDFDocumentAttribute.titleAttribute] as? String == "Box 3")
        #expect((attributes[PDFDocumentAttribute.subjectAttribute] as? String)?.contains("3600 x 2400 px") == true)
    }

    @Test func rejectsNonPDF() {
        #expect(throws: ScanProvenancePDFError.unreadablePDF) { try Self.full.writePDF(to: Data("nope".utf8)) }
    }
}

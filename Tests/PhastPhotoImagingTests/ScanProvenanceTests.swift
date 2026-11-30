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
        #expect(String(decoding: written, as: UTF8.self).contains("/Keywords (scan, Epson, FF-680W"))  // a text string, not an array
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

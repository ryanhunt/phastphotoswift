import CoreGraphics
import Foundation
import PDFKit

/// Failures of the PDF metadata writer.
public enum ScanProvenancePDFError: Error, Equatable, Sendable {
    /// The data is not a PDF PDFKit can open.
    case unreadablePDF
    /// PDFKit could not write the document back.
    case writeFailed
}

/// PDF has no EXIF: provenance goes in the document information dictionary (shown by Preview's Inspector,
/// Acrobat's Document Properties, `mdls` and Spotlight). PDFKit writes only that dictionary, no XMP metadata
/// stream (checked on macOS 27.2). PDFKit on macOS 26 (26.7.2) replaces `Producer`, `CreationDate` and `ModDate`
/// with its own when it writes; macOS 27.2 keeps the values set here. iOS not checked.
///
/// | field | PDF key |
/// |---|---|
/// | summary (scanner, date, dpi, colour, side, size) | `Subject` |
/// | scanner (make, model, firmware) | `Creator` (the device the document came from) |
/// | software | `Producer` |
/// | scanned at | `CreationDate` (and `ModDate`) |
/// | make, model, resolution, colour, "scan" | `Keywords`, one comma-separated text string as the PDF spec has it |
///
/// The page size of a scanned page is already in the PDF (its media box), so the summary carries pixels only
/// when you pass them. The serial number is left out of PDFs: documents get shared more than photos do.
extension ScanProvenance {
    /// The info dictionary keys and values for CoreGraphics' `CGContext(consumer:mediaBox:_:)` /
    /// `UIGraphicsPDFRenderer` (`kCGPDFContext*` keys), for apps that draw their own PDFs.
    public func cgPDFAuxiliaryInfo(title: String? = nil, width: Int? = nil, height: Int? = nil) -> [CFString: Any] {
        var info: [CFString: Any] = [kCGPDFContextSubject: summary(width: width, height: height)]
        if let title, !title.isEmpty { info[kCGPDFContextTitle] = title }
        if let creator = scannerDescription ?? software { info[kCGPDFContextCreator] = creator }
        if !keywords.isEmpty { info[kCGPDFContextKeywords] = keywordText as CFString }
        return info
    }

    /// The same as PDFKit document attributes, for `PDFDocument.documentAttributes`.
    public func pdfDocumentInfo(title: String? = nil, width: Int? = nil, height: Int? = nil) -> [PDFDocumentAttribute: Any] {
        var info: [PDFDocumentAttribute: Any] = [.subjectAttribute: summary(width: width, height: height)]
        if let title, !title.isEmpty { info[.titleAttribute] = title }
        if let creator = scannerDescription ?? software { info[.creatorAttribute] = creator }
        if let software, !software.isEmpty { info[.producerAttribute] = software }
        if let scannedAt {
            info[.creationDateAttribute] = scannedAt
            info[.modificationDateAttribute] = scannedAt
        }
        // A string, not an array: PDFKit writes an array as `[ (a) (b) ]`, which the spec doesn't allow for
        // Keywords. PDFKit still reads the string back as a list.
        if !keywords.isEmpty { info[.keywordsAttribute] = keywordText }
        return info
    }

    /// Returns the PDF with the provenance merged into its document information (other keys are kept).
    public func writePDF(to data: Data, title: String? = nil) throws -> Data {
        guard let document = PDFDocument(data: data) else { throw ScanProvenancePDFError.unreadablePDF }
        var attributes = document.documentAttributes ?? [:]
        for (key, value) in pdfDocumentInfo(title: title) { attributes[key] = value }
        document.documentAttributes = attributes
        guard let out = document.dataRepresentation() else { throw ScanProvenancePDFError.writeFailed }
        return out
    }

    /// Writes the provenance into the PDF file in place (atomically).
    public func writePDF(toFileAt url: URL, title: String? = nil) throws {
        try writePDF(to: Data(contentsOf: url), title: title).write(to: url, options: .atomic)
    }

    var keywords: [String] {
        var words = ["scan"]
        for value in [make, model, colorMode] { if let value, !value.isEmpty { words.append(value) } }
        if let resolution { words.append("\(resolution) dpi") }
        return words
    }

    /// `scan, Epson, FF-680W, color, 600 dpi`.
    var keywordText: String { keywords.joined(separator: ", ") }
}

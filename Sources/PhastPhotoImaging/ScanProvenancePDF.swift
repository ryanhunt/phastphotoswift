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
    public func pdfDocumentInfo(title: String? = nil, author: String? = nil, width: Int? = nil,
                                height: Int? = nil) -> [PDFDocumentAttribute: Any] {
        var info: [PDFDocumentAttribute: Any] = [.subjectAttribute: summary(width: width, height: height)]
        if let title, !title.isEmpty { info[.titleAttribute] = title }
        if let author, !author.isEmpty { info[.authorAttribute] = author }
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

    /// Returns the PDF with the provenance merged into its document information. What the document already says
    /// wins where it is about the document: an existing `Subject` and `Creator` are kept, `Keywords` are merged
    /// (no duplicates, existing ones first), and `Title` changes only when you pass one. `Producer` and the dates
    /// are set, since they describe this scan. Every other key is kept. `Author` changes only when you pass one.
    public func writePDF(to data: Data, title: String? = nil, author: String? = nil) throws -> Data {
        guard let document = PDFDocument(data: data) else { throw ScanProvenancePDFError.unreadablePDF }
        write(to: document, title: title, author: author)
        guard let out = document.dataRepresentation() else { throw ScanProvenancePDFError.writeFailed }
        return out
    }

    /// The same merge into a `PDFDocument` the app already holds (the shape scansnipswift's has).
    public func write(to document: PDFDocument, title: String? = nil, author: String? = nil) {
        var attributes = document.documentAttributes ?? [:]
        func has(_ key: PDFDocumentAttribute) -> Bool { (attributes[key] as? String).map { !$0.isEmpty } ?? false }
        for (key, value) in pdfDocumentInfo(title: title, author: author) {
            switch key {
            case .subjectAttribute where has(key), .creatorAttribute where has(key): continue
            case .keywordsAttribute: attributes[key] = Self.mergedKeywords(attributes[key], keywords)
            default: attributes[key] = value
            }
        }
        document.documentAttributes = attributes
    }

    /// Writes the provenance into the PDF file in place (atomically).
    public func writePDF(toFileAt url: URL, title: String? = nil, author: String? = nil) throws {
        try writePDF(to: Data(contentsOf: url), title: title, author: author).write(to: url, options: .atomic)
    }

    var keywords: [String] {
        var words = ["scan"]
        for value in [make, model, colorMode] { if let value, !value.isEmpty { words.append(value) } }
        if let resolution { words.append("\(resolution) dpi") }
        return words
    }

    /// Existing keywords (PDFKit reads them as a list or a string) followed by the new ones not already there,
    /// as one comma-separated string.
    static func mergedKeywords(_ existing: Any?, _ new: [String]) -> String {
        var words: [String] = []
        if let list = existing as? [String] { words = list }
        if let text = existing as? String { words = text.split(separator: ",").map(String.init) }
        words = words.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        for word in new where !words.contains(where: { $0.caseInsensitiveCompare(word) == .orderedSame }) { words.append(word) }
        return words.joined(separator: ", ")
    }

    /// `scan, Epson, FF-680W, color, 600 dpi`.
    var keywordText: String { keywords.joined(separator: ", ") }
}

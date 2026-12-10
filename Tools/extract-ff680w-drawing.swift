#!/usr/bin/env swift
// Extracts the line drawing of the FF-680W (front view) from the user's own copy of Epson's User's Guide, without
// the numbered callouts, as vector PDF, SVG and a transparent PNG. macOS only; needs nothing but the Swift toolchain.
//
//     swift Tools/extract-ff680w-drawing.swift [--manual PATH] [--page N] [--out DIR] [--png-width N]
//
// The drawing is Epson's artwork. This script ships none of it: it reads the manual that Epson's installer puts in
// /Applications/Epson Software. Keep the output out of the repository (the default folder, EpsonArtwork/, is
// git-ignored).
//
// How it works. "Part Names and Functions" (page 10 of the English guide of March 2020) draws the scanner as black
// stroked paths, then paints each callout on top: a white outline, a blue line and dot, and a black numbered circle.
// The script reads the page's content stream with CGPDFScanner, follows the graphics state (CTM, line style, colours),
// and keeps the run of black, stroke-only paths that the first callout ends. Text starts a new run, so the rule under
// the page heading is not taken. The kept paths are drawn again into a page cut to their bounds.

import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

// MARK: - Arguments

let defaultManual = "/Applications/Epson Software/Epson Manual/EPSON FF-680W/useg/EN/manual.pdf"
let usage = """
    usage: swift Tools/extract-ff680w-drawing.swift [--manual PATH] [--page N] [--out DIR] [--png-width N]
      --manual     the FF-680W User's Guide (default: \(defaultManual))
      --page       page number, from 1 (default: the page with "Part Names and Functions" that has a drawing)
      --out        output folder (default: EpsonArtwork)
      --png-width  width of the PNG in pixels (default: 1024)
    """

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

var manualPath = defaultManual
var pageNumber: Int?
var outputPath = "EpsonArtwork"
var pngWidth = 1024
var arguments = CommandLine.arguments.dropFirst()
while let argument = arguments.popFirst() {
    func value() -> String {
        guard let next = arguments.popFirst() else { fail("\(argument) needs a value\n\(usage)") }
        return next
    }
    switch argument {
    case "--manual": manualPath = value()
    case "--page":
        guard let number = Int(value()) else { fail("--page needs a number") }
        pageNumber = number
    case "--out": outputPath = value()
    case "--png-width":
        guard let width = Int(value()), width > 0 else { fail("--png-width needs a number above 0") }
        pngWidth = width
    case "-h", "--help": print(usage); exit(0)
    default: fail("unknown argument \(argument)\n\(usage)")
    }
}

// MARK: - Reading the content stream

/// A colour as its components: 1 is grey, 3 RGB, 4 CMYK; empty when not known (a named or pattern colour space).
typealias Colour = [CGFloat]

func isBlack(_ colour: Colour) -> Bool {
    switch colour.count {
    case 1, 3: return colour.allSatisfy { $0 == 0 }
    case 4: return colour[0] == 0 && colour[1] == 0 && colour[2] == 0 && colour[3] == 1
    default: return false
    }
}

struct GraphicsState {
    var ctm = CGAffineTransform.identity
    var lineWidth: CGFloat = 1
    var cap = CGLineCap.butt
    var join = CGLineJoin.miter
    var miterLimit: CGFloat = 10
    var dash: [CGFloat] = []
    var dashPhase: CGFloat = 0
    var stroke: Colour = [0]
    var fill: Colour = [0]
    /// Components of a colour in the current colour spaces: 0 for a pattern, nil when not known.
    var strokeComponents: Int? = 1
    var fillComponents: Int? = 1

    /// How much the CTM scales lengths, for line widths and dashes in page space.
    var scale: CGFloat { (abs(ctm.a * ctm.d - ctm.b * ctm.c)).squareRoot() }
}

/// A painted path, in page space.
struct Mark {
    let path: CGPath
    let stroked: Bool
    let filled: Bool
    let state: GraphicsState

    var lineWidth: CGFloat { state.lineWidth * state.scale }
    var dash: [CGFloat] { state.dash.map { $0 * state.scale } }
    var bounds: CGRect { path.boundingBoxOfPath.insetBy(dx: -lineWidth / 2, dy: -lineWidth / 2) }
}

enum Event {
    case paint(Mark)
    case text
    case image
}

final class Interpreter {
    var state = GraphicsState()
    var saved: [GraphicsState] = []
    var path = CGMutablePath()
    var events: [Event] = []
    /// The page's /ColorSpace resources, for the colour spaces `CS` and `cs` name.
    var colourSpaces: CGPDFDictionaryRef?

    func paint(stroke: Bool, fill: Bool, close: Bool = false) {
        if close { path.closeSubpath() }
        if !path.isEmpty { events.append(.paint(Mark(path: path, stroked: stroke, filled: fill, state: state))) }
        path = CGMutablePath()
    }

    func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y).applying(state.ctm) }
}

func interpreter(_ info: UnsafeMutableRawPointer?) -> Interpreter {
    Unmanaged<Interpreter>.fromOpaque(info!).takeUnretainedValue()
}

/// Pops `count` numbers, returned in the order they were written.
func numbers(_ scanner: CGPDFScannerRef, _ count: Int) -> [CGFloat]? {
    var values: [CGFloat] = []
    for _ in 0..<count {
        var value: CGPDFReal = 0
        guard CGPDFScannerPopNumber(scanner, &value) else { return nil }
        values.append(value)
    }
    return values.reversed()
}

/// How many components a colour in the named colour space has: 0 for a pattern, nil when not known.
func componentCount(_ name: String, in resources: CGPDFDictionaryRef?) -> Int? {
    switch name {
    case "DeviceGray", "CalGray", "G", "Indexed", "Separation": return 1
    case "DeviceRGB", "CalRGB", "RGB", "Lab": return 3
    case "DeviceCMYK", "CMYK": return 4
    case "Pattern": return 0
    default: break
    }
    var object: CGPDFObjectRef?
    guard let resources, CGPDFDictionaryGetObject(resources, name, &object), let object else { return nil }
    var alias: UnsafePointer<CChar>?
    if CGPDFObjectGetValue(object, .name, &alias), let alias { return componentCount(String(cString: alias), in: nil) }
    var array: CGPDFArrayRef?
    var family: UnsafePointer<CChar>?
    guard CGPDFObjectGetValue(object, .array, &array), let array, CGPDFArrayGetName(array, 0, &family), let family else {
        return nil
    }
    switch String(cString: family) {
    case "ICCBased":
        var stream: CGPDFStreamRef?
        var count: CGPDFInteger = 0
        guard CGPDFArrayGetStream(array, 1, &stream), let stream, let dictionary = CGPDFStreamGetDictionary(stream),
              CGPDFDictionaryGetInteger(dictionary, "N", &count)
        else { return nil }
        return count
    case "DeviceN":
        var names: CGPDFArrayRef?
        guard CGPDFArrayGetArray(array, 1, &names), let names else { return nil }
        return CGPDFArrayGetCount(names)
    case let other: return componentCount(other, in: nil)
    }
}

/// Sets the colour space named by `CS` or `cs` and returns its initial colour (black, or not known).
func setColourSpace(_ scanner: CGPDFScannerRef, _ it: Interpreter, stroke: Bool) -> Colour {
    var pointer: UnsafePointer<CChar>?
    let name = CGPDFScannerPopName(scanner, &pointer) ? pointer.map { String(cString: $0) } : nil
    let count = name.flatMap { componentCount($0, in: it.colourSpaces) }
    if stroke { it.state.strokeComponents = count } else { it.state.fillComponents = count }
    if name == "DeviceCMYK" { return [0, 0, 0, 1] }
    return count.map { Colour(repeating: 0, count: $0) } ?? []
}

/// The operands of `SC`, `SCN`, `sc` and `scn`, as many as the colour space has; nothing known for a pattern or a
/// colour space the page does not describe.
func colourOperands(_ scanner: CGPDFScannerRef, components: Int?) -> Colour {
    guard let components, components > 0 else { return [] }
    return numbers(scanner, components) ?? []
}

func makeOperatorTable() -> CGPDFOperatorTableRef {
    guard let table = CGPDFOperatorTableCreate() else { fail("could not make a PDF operator table") }
    // Graphics state
    CGPDFOperatorTableSetCallback(table, "q") { _, info in
        let it = interpreter(info); it.saved.append(it.state)
    }
    CGPDFOperatorTableSetCallback(table, "Q") { _, info in
        let it = interpreter(info); if let state = it.saved.popLast() { it.state = state }
    }
    CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in
        guard let m = numbers(scanner, 6) else { return }
        let it = interpreter(info)
        it.state.ctm = CGAffineTransform(a: m[0], b: m[1], c: m[2], d: m[3], tx: m[4], ty: m[5]).concatenating(it.state.ctm)
    }
    CGPDFOperatorTableSetCallback(table, "w") { scanner, info in
        if let v = numbers(scanner, 1) { interpreter(info).state.lineWidth = v[0] }
    }
    CGPDFOperatorTableSetCallback(table, "J") { scanner, info in
        if let v = numbers(scanner, 1) { interpreter(info).state.cap = CGLineCap(rawValue: Int32(v[0])) ?? .butt }
    }
    CGPDFOperatorTableSetCallback(table, "j") { scanner, info in
        if let v = numbers(scanner, 1) { interpreter(info).state.join = CGLineJoin(rawValue: Int32(v[0])) ?? .miter }
    }
    CGPDFOperatorTableSetCallback(table, "M") { scanner, info in
        if let v = numbers(scanner, 1) { interpreter(info).state.miterLimit = v[0] }
    }
    CGPDFOperatorTableSetCallback(table, "d") { scanner, info in
        var phase: CGPDFReal = 0
        var array: CGPDFArrayRef?
        guard CGPDFScannerPopNumber(scanner, &phase), CGPDFScannerPopArray(scanner, &array), let array else { return }
        var lengths: [CGFloat] = []
        for index in 0..<CGPDFArrayGetCount(array) {
            var length: CGPDFReal = 0
            if CGPDFArrayGetNumber(array, index, &length) { lengths.append(length) }
        }
        let it = interpreter(info)
        it.state.dash = lengths
        it.state.dashPhase = phase
    }
    // Colours
    CGPDFOperatorTableSetCallback(table, "G") { s, info in if let v = numbers(s, 1) { interpreter(info).state.stroke = v } }
    CGPDFOperatorTableSetCallback(table, "g") { s, info in if let v = numbers(s, 1) { interpreter(info).state.fill = v } }
    CGPDFOperatorTableSetCallback(table, "RG") { s, info in if let v = numbers(s, 3) { interpreter(info).state.stroke = v } }
    CGPDFOperatorTableSetCallback(table, "rg") { s, info in if let v = numbers(s, 3) { interpreter(info).state.fill = v } }
    CGPDFOperatorTableSetCallback(table, "K") { s, info in if let v = numbers(s, 4) { interpreter(info).state.stroke = v } }
    CGPDFOperatorTableSetCallback(table, "k") { s, info in if let v = numbers(s, 4) { interpreter(info).state.fill = v } }
    CGPDFOperatorTableSetCallback(table, "CS") { s, info in
        let it = interpreter(info); it.state.stroke = setColourSpace(s, it, stroke: true)
    }
    CGPDFOperatorTableSetCallback(table, "cs") { s, info in
        let it = interpreter(info); it.state.fill = setColourSpace(s, it, stroke: false)
    }
    CGPDFOperatorTableSetCallback(table, "SC") { s, info in
        let it = interpreter(info); it.state.stroke = colourOperands(s, components: it.state.strokeComponents)
    }
    CGPDFOperatorTableSetCallback(table, "SCN") { s, info in
        let it = interpreter(info); it.state.stroke = colourOperands(s, components: it.state.strokeComponents)
    }
    CGPDFOperatorTableSetCallback(table, "sc") { s, info in
        let it = interpreter(info); it.state.fill = colourOperands(s, components: it.state.fillComponents)
    }
    CGPDFOperatorTableSetCallback(table, "scn") { s, info in
        let it = interpreter(info); it.state.fill = colourOperands(s, components: it.state.fillComponents)
    }
    // Path construction
    CGPDFOperatorTableSetCallback(table, "m") { scanner, info in
        guard let p = numbers(scanner, 2) else { return }
        let it = interpreter(info); it.path.move(to: it.point(p[0], p[1]))
    }
    CGPDFOperatorTableSetCallback(table, "l") { scanner, info in
        guard let p = numbers(scanner, 2) else { return }
        let it = interpreter(info); if !it.path.isEmpty { it.path.addLine(to: it.point(p[0], p[1])) }
    }
    CGPDFOperatorTableSetCallback(table, "c") { scanner, info in
        guard let p = numbers(scanner, 6) else { return }
        let it = interpreter(info)
        guard !it.path.isEmpty else { return }
        it.path.addCurve(to: it.point(p[4], p[5]), control1: it.point(p[0], p[1]), control2: it.point(p[2], p[3]))
    }
    CGPDFOperatorTableSetCallback(table, "v") { scanner, info in
        guard let p = numbers(scanner, 4) else { return }
        let it = interpreter(info)
        guard !it.path.isEmpty else { return }
        it.path.addCurve(to: it.point(p[2], p[3]), control1: it.path.currentPoint, control2: it.point(p[0], p[1]))
    }
    CGPDFOperatorTableSetCallback(table, "y") { scanner, info in
        guard let p = numbers(scanner, 4) else { return }
        let it = interpreter(info)
        guard !it.path.isEmpty else { return }
        let end = it.point(p[2], p[3])
        it.path.addCurve(to: end, control1: it.point(p[0], p[1]), control2: end)
    }
    CGPDFOperatorTableSetCallback(table, "h") { _, info in
        let it = interpreter(info); if !it.path.isEmpty { it.path.closeSubpath() }
    }
    CGPDFOperatorTableSetCallback(table, "re") { scanner, info in
        guard let r = numbers(scanner, 4) else { return }
        let it = interpreter(info)
        it.path.addRect(CGRect(x: r[0], y: r[1], width: r[2], height: r[3]), transform: it.state.ctm)
    }
    // Painting; clipping (W, W*) changes nothing kept here, and its path ends with n.
    CGPDFOperatorTableSetCallback(table, "S") { _, info in interpreter(info).paint(stroke: true, fill: false) }
    CGPDFOperatorTableSetCallback(table, "s") { _, info in interpreter(info).paint(stroke: true, fill: false, close: true) }
    CGPDFOperatorTableSetCallback(table, "f") { _, info in interpreter(info).paint(stroke: false, fill: true) }
    CGPDFOperatorTableSetCallback(table, "F") { _, info in interpreter(info).paint(stroke: false, fill: true) }
    CGPDFOperatorTableSetCallback(table, "f*") { _, info in interpreter(info).paint(stroke: false, fill: true) }
    CGPDFOperatorTableSetCallback(table, "B") { _, info in interpreter(info).paint(stroke: true, fill: true) }
    CGPDFOperatorTableSetCallback(table, "B*") { _, info in interpreter(info).paint(stroke: true, fill: true) }
    CGPDFOperatorTableSetCallback(table, "b") { _, info in interpreter(info).paint(stroke: true, fill: true, close: true) }
    CGPDFOperatorTableSetCallback(table, "b*") { _, info in interpreter(info).paint(stroke: true, fill: true, close: true) }
    CGPDFOperatorTableSetCallback(table, "n") { _, info in interpreter(info).path = CGMutablePath() }
    // Anything else that marks the page breaks a run of line art.
    CGPDFOperatorTableSetCallback(table, "BT") { _, info in interpreter(info).events.append(.text) }
    CGPDFOperatorTableSetCallback(table, "Do") { _, info in interpreter(info).events.append(.image) }
    CGPDFOperatorTableSetCallback(table, "sh") { _, info in interpreter(info).events.append(.image) }
    CGPDFOperatorTableSetCallback(table, "EI") { _, info in interpreter(info).events.append(.image) }
    return table
}

/// The page's /Resources /ColorSpace dictionary, looking up the page tree when the page inherits its resources.
func colourSpaces(of page: CGPDFPage) -> CGPDFDictionaryRef? {
    var node = page.dictionary
    while let dictionary = node {
        var resources: CGPDFDictionaryRef?
        var spaces: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources), let resources {
            return CGPDFDictionaryGetDictionary(resources, "ColorSpace", &spaces) ? spaces : nil
        }
        var parent: CGPDFDictionaryRef?
        node = CGPDFDictionaryGetDictionary(dictionary, "Parent", &parent) ? parent : nil
    }
    return nil
}

func events(on page: CGPDFPage) -> [Event] {
    let it = Interpreter()
    it.colourSpaces = colourSpaces(of: page)
    let table = makeOperatorTable()
    let stream = CGPDFContentStreamCreateWithPage(page)
    let scanner = CGPDFScannerCreate(stream, table, Unmanaged.passUnretained(it).toOpaque())
    CGPDFScannerScan(scanner)
    CGPDFScannerRelease(scanner)
    CGPDFContentStreamRelease(stream)
    CGPDFOperatorTableRelease(table)
    return it.events
}

/// The run of black, stroke-only paths that ends at the first other paint (the first callout). Text and images start a
/// new run. Nil when the page has no such run.
func lineDrawing(in events: [Event]) -> [Mark]? {
    var run: [Mark] = []
    for event in events {
        switch event {
        case .text, .image:
            run = []
        case .paint(let mark):
            if mark.stroked && !mark.filled && isBlack(mark.state.stroke) {
                run.append(mark)
            } else if !run.isEmpty {
                return run
            }
        }
    }
    return nil
}

// MARK: - Finding the page

let manualURL = URL(fileURLWithPath: (manualPath as NSString).expandingTildeInPath)
guard let document = CGPDFDocument(manualURL as CFURL) else {
    fail("no PDF at \(manualURL.path); is Epson's FF-680W manual installed? Pass its path with --manual")
}

let candidates: [Int]
if let pageNumber {
    guard (1...document.numberOfPages).contains(pageNumber) else {
        fail("--page \(pageNumber) is not in the manual (1 to \(document.numberOfPages))")
    }
    candidates = [pageNumber]
} else {
    guard let text = PDFDocument(url: manualURL) else { fail("PDFKit could not open \(manualURL.path)") }
    candidates = (0..<text.pageCount).filter { index in
        text.page(at: index)?.string?.contains("Part Names and Functions") == true
    }.map { $0 + 1 }
}

var found: (page: Int, marks: [Mark])?
for number in candidates {
    if let page = document.page(at: number), let marks = lineDrawing(in: events(on: page)) {
        found = (number, marks)
        break
    }
}
guard let found else {
    let pages = candidates.map(String.init).joined(separator: ", ")
    fail("found no line drawing with callouts on page(s) \(pages) of the manual; "
        + "this manual may differ from the one the script was written for")
}

// MARK: - Writing

let margin: CGFloat = 4
let box = found.marks.map(\.bounds).reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -margin, dy: -margin)

func draw(_ marks: [Mark], in context: CGContext) {
    context.translateBy(x: -box.minX, y: -box.minY)
    context.setStrokeColor(gray: 0, alpha: 1)
    for mark in marks {
        context.setLineWidth(mark.lineWidth)
        context.setLineCap(mark.state.cap)
        context.setLineJoin(mark.state.join)
        context.setMiterLimit(mark.state.miterLimit)
        context.setLineDash(phase: mark.state.dashPhase * mark.state.scale, lengths: mark.dash)
        context.addPath(mark.path)
        context.strokePath()
    }
}

let outputURL = URL(fileURLWithPath: (outputPath as NSString).expandingTildeInPath, isDirectory: true)
do {
    try FileManager.default.createDirectory(at: outputURL, withIntermediateDirectories: true)
} catch {
    fail("could not make \(outputURL.path): \(error.localizedDescription)")
}
let name = "ff680w-front"

// Vector PDF
let pdfURL = outputURL.appendingPathComponent(name + ".pdf")
var mediaBox = CGRect(origin: .zero, size: box.size)
let pdfInfo = [
    kCGPDFContextTitle: "Epson FF-680W, front (from Epson's User's Guide, page \(found.page))",
    kCGPDFContextCreator: "phastphotoswift Tools/extract-ff680w-drawing.swift",
] as CFDictionary
guard let pdf = CGContext(pdfURL as CFURL, mediaBox: &mediaBox, pdfInfo) else { fail("could not write \(pdfURL.path)") }
pdf.beginPDFPage(nil)
draw(found.marks, in: pdf)
pdf.endPDFPage()
pdf.closePDF()

// SVG, in points, y down
func svgNumber(_ value: CGFloat) -> String {
    var text = String(format: "%.3f", Double(value))
    while text.hasSuffix("0") { text.removeLast() }
    if text.hasSuffix(".") { text.removeLast() }
    return text == "-0" ? "0" : text
}

func svgPoint(_ p: CGPoint) -> String { svgNumber(p.x - box.minX) + " " + svgNumber(box.maxY - p.y) }

let capNames: [CGLineCap: String] = [.butt: "butt", .round: "round", .square: "square"]
let joinNames: [CGLineJoin: String] = [.miter: "miter", .round: "round", .bevel: "bevel"]
var svg = """
    <?xml version="1.0" encoding="UTF-8"?>
    <svg xmlns="http://www.w3.org/2000/svg" width="\(svgNumber(box.width))" height="\(svgNumber(box.height))" \
    viewBox="0 0 \(svgNumber(box.width)) \(svgNumber(box.height))">
    <g fill="none" stroke="#000">

    """
for mark in found.marks {
    var d: [String] = []
    mark.path.applyWithBlock { element in
        let e = element.pointee
        switch e.type {
        case .moveToPoint: d.append("M" + svgPoint(e.points[0]))
        case .addLineToPoint: d.append("L" + svgPoint(e.points[0]))
        case .addQuadCurveToPoint: d.append("Q" + svgPoint(e.points[0]) + " " + svgPoint(e.points[1]))
        case .addCurveToPoint:
            d.append("C" + svgPoint(e.points[0]) + " " + svgPoint(e.points[1]) + " " + svgPoint(e.points[2]))
        case .closeSubpath: d.append("Z")
        @unknown default: break
        }
    }
    var attributes = "stroke-width=\"\(svgNumber(mark.lineWidth))\""
    attributes += " stroke-linecap=\"\(capNames[mark.state.cap] ?? "butt")\""
    attributes += " stroke-linejoin=\"\(joinNames[mark.state.join] ?? "miter")\""
    if mark.state.join == .miter { attributes += " stroke-miterlimit=\"\(svgNumber(mark.state.miterLimit))\"" }
    if !mark.dash.isEmpty {
        attributes += " stroke-dasharray=\"\(mark.dash.map(svgNumber).joined(separator: " "))\""
        attributes += " stroke-dashoffset=\"\(svgNumber(mark.state.dashPhase * mark.state.scale))\""
    }
    svg += "<path \(attributes) d=\"\(d.joined(separator: " "))\"/>\n"
}
svg += "</g>\n</svg>\n"
let svgURL = outputURL.appendingPathComponent(name + ".svg")
do { try svg.write(to: svgURL, atomically: true, encoding: .utf8) } catch { fail("could not write \(svgURL.path): \(error)") }

// Transparent PNG
let pixelScale = CGFloat(pngWidth) / box.width
let pngHeight = Int((box.height * pixelScale).rounded(.up))
guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
      let bitmap = CGContext(data: nil, width: pngWidth, height: pngHeight, bitsPerComponent: 8, bytesPerRow: 0,
                             space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
else { fail("could not make a \(pngWidth) × \(pngHeight) bitmap") }
bitmap.scaleBy(x: pixelScale, y: pixelScale)
draw(found.marks, in: bitmap)
let pngURL = outputURL.appendingPathComponent(name + ".png")
guard let image = bitmap.makeImage(),
      let destination = CGImageDestinationCreateWithURL(pngURL as CFURL, UTType.png.identifier as CFString, 1, nil)
else { fail("could not write \(pngURL.path)") }
CGImageDestinationAddImage(destination, image, nil)
guard CGImageDestinationFinalize(destination) else { fail("could not write \(pngURL.path)") }

print("""
    Page \(found.page): \(found.marks.count) paths, \(svgNumber(box.width)) × \(svgNumber(box.height)) pt
    \(pdfURL.path)
    \(svgURL.path)
    \(pngURL.path) (\(pngWidth) × \(pngHeight))
    This is Epson's artwork from your copy of the manual: keep it out of the repository.
    """)

import Foundation
import ImageIO
import os
import Testing
@testable import phastphoto
import PhastPhotoImaging
import PhastPhotoPipeline
import PhastPhotoProtocol
import PhastPhotoScanner
import PhastPhotoVision

/// Synthetic scans: a 280x180 print on grey backing, as JPEG.
private enum Scans {
    static func scan(_ printPixel: (Int, Int) -> RGB) throws -> Data {
        try RGBImage(width: 360, height: 240) { x, y in
            x >= 40 && x < 320 && y >= 30 && y < 210 ? printPixel(x - 40, y - 30) : RGB(176, 172, 165)
        }.jpegData(quality: 0.95)
    }

    static func picture(seed: Int = 0) throws -> Data {
        try scan { x, y in
            [RGB(200, 40, 40), RGB(40, 150, 60), RGB(30, 60, 190), RGB(240, 210, 60)][((x + seed * 37) / 35 + y / 45) % 4]
        }
    }

    static func blankBack() throws -> Data { try scan { _, _ in RGB(236, 232, 222) } }

    static func stampedBack() throws -> Data {
        try scan { x, y in x >= 100 && x < 170 && y >= 60 && y < 110 ? RGB(60, 60, 150) : RGB(236, 232, 222) }
    }
}

private struct FakeAnalyzer: PrintAnalyzer {
    var backText = ""
    var rotation = RotationDecision(degrees: 90, decided: true)
    func readBack(_ back: RGBImage) async throws -> String { backText }
    func rotation(of picture: RGBImage) async -> RotationDecision { rotation }
    func eyes(in picture: RGBImage) async throws -> [EyePosition] { [] }
}

/// Collects log lines from a ``PrintFolder``.
private final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [String] = []
    var lines: [String] { lock.withLock { _lines } }
    func append(_ line: String) { lock.withLock { _lines.append(line) } }
}

private func temporaryFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "phastphoto-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func names(in folder: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
}

@Suite struct RawScanFilesTests {
    @Test func parsesSpoolNames() {
        #expect(RawScanFiles.parse("20261127-101500_scan_007.jpg")! == ("20261127-101500_scan_000007", false))
        #expect(RawScanFiles.parse("20261127-101500_scan_007_back.jpg")! == ("20261127-101500_scan_000007", true))
        #expect(RawScanFiles.parse("20261127-101500-2_scan_007_back.jpg")! == ("20261127-101500-2_scan_000007", true))
        #expect(RawScanFiles.parse("20261127-101500_my_album_1234.jpg")! == ("20261127-101500_my_album_001234", false))
        #expect(RawScanFiles.parse("IMG_0001.jpg") == nil)
        #expect(RawScanFiles.parse("scan_001.jpg") == nil)
        #expect(RawScanFiles.parse("20261127-101500_scan_7.jpg") == nil)
        #expect(RawScanFiles.parse("20261127-101500_scan_007.png") == nil)
        #expect(RawScanFiles.parse("2026112-101500_scan_007.jpg") == nil)
    }

    /// Numbers sort as numbers (1000 after 999), backs pair with their pictures, other files come last.
    @Test func groupsPrintsInScanOrder() {
        let urls = ["20261127-101500_scan_1000.jpg", "20261127-101500_scan_999_back.jpg", "IMG_0002.jpg",
                    "20261127-101500_scan_999.jpg", "IMG_0001.jpg"].map { URL(filePath: "/x/\($0)") }
        let (prints, ignored) = RawScanFiles.prints(in: urls, mode: .both)
        #expect(ignored.isEmpty)
        #expect(prints.map { [$0.back?.lastPathComponent, $0.picture?.lastPathComponent] } == [
            ["20261127-101500_scan_999_back.jpg", "20261127-101500_scan_999.jpg"],
            [nil, "20261127-101500_scan_1000.jpg"],
            [nil, "IMG_0001.jpg"],
            [nil, "IMG_0002.jpg"],
        ])
    }

    /// RawSpool's collision suffix sorts as a number after the plain stamp (as text, "-" sorts before "_").
    @Test func collisionSuffixesSortAfterThePlainStamp() {
        let urls = ["S-10_scan_001.jpg", "S-2_scan_001.jpg", "S_scan_002.jpg", "S_scan_001.jpg"]
            .map { URL(filePath: "/x/20261127-101500\($0.dropFirst())") }
        let order = RawScanFiles.prints(in: urls, mode: .fast).prints.map { $0.picture!.lastPathComponent }
        #expect(order == ["20261127-101500_scan_001.jpg", "20261127-101500_scan_002.jpg",
                          "20261127-101500-2_scan_001.jpg", "20261127-101500-10_scan_001.jpg"])
    }

    @Test func ignoresSidesTheModeDoesNotRead() {
        let urls = ["20261127-101500_scan_001_back.jpg", "20261127-101500_scan_001.jpg"].map { URL(filePath: "/x/\($0)") }
        let fast = RawScanFiles.prints(in: urls, mode: .fast)
        #expect(fast.prints == [RawScanFiles.Print(picture: urls[1], back: nil)])
        #expect(fast.ignored.map(\.0) == [urls[0]])
        let back = RawScanFiles.prints(in: urls, mode: .back)
        #expect(back.prints == [RawScanFiles.Print(picture: nil, back: urls[0])])
        #expect(back.ignored.map(\.0) == [urls[1]])
    }
}

@Suite struct PrintFolderTests {
    /// Two prints in both mode: a blank back is skipped, a stamped one kept; the second picture repeats the
    /// first and is flagged; files get the folder's names; the enhanced copies go to Enhanced/.
    @Test func savesKeptSidesAndFlagsDuplicates() async throws {
        let out = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: out) }
        let log = Log()
        var settings = PrintPipelineSettings(enhancement: EnhancementOptions())
        settings.metadata.album = "Test"
        let folder = PrintFolder(directory: out, mode: .both, settings: settings, analyzer: FakeAnalyzer(), stamp: "S",
                                 warmUp: false, log: log.append)
        await folder.add(ScannedPage(index: 0, side: .a, width: 0, height: 0, jpeg: try Scans.blankBack()))
        await folder.add(ScannedPage(index: 0, side: .b, width: 0, height: 0, jpeg: try Scans.picture()))
        await folder.add(ScannedPage(index: 1, side: .a, width: 0, height: 0, jpeg: try Scans.stampedBack()))
        await folder.add(ScannedPage(index: 1, side: .b, width: 0, height: 0, jpeg: try Scans.picture()))
        let totals = await folder.finish()

        #expect(totals == PrintFolder.Totals(prints: 2, picturesSaved: 2, backsSaved: 1, skipped: 1, duplicates: 1, failed: 0))
        #expect(names(in: out) == ["Enhanced", "S_scan_001.jpg", "S_scan_002.jpg", "S_scan_002_back.jpg"])
        #expect(names(in: out.appending(path: "Enhanced")) == ["S_scan_001.jpg", "S_scan_002.jpg"])
        #expect(FileManager.default.fileExists(atPath: out.appending(path: PrintFolder.duplicateCache).path))
        let picture = try Data(contentsOf: out.appending(path: "S_scan_001.jpg"))
        #expect(PhotoOrientation.rotation(of: picture) == 90)
        #expect(try PhotoMetadata.read(from: picture).album == "Test")
        #expect(log.lines.contains { $0.hasPrefix("print 1: back skipped: blank back") })
        #expect(log.lines.contains { $0.hasPrefix("print 2:") && $0.contains("duplicate of S_scan_001.jpg") })
    }

    /// A raw stamped by `scan --metadata` keeps its scanner, scan time and colour through the pipeline (crop,
    /// rotation, enhanced copy), with or without `--metadata`; the saved size and side are always brought up to
    /// date (the raw here says "back side" and 360 x 240). Its serial reaches the copies only with
    /// `--metadata-serial`. The folder's provenance is the one `process --metadata` builds.
    @Test(arguments: [(false, false), (true, false), (true, true), (false, true)])
    func provenanceFollowsTheRawScan(metadata: Bool, keepSerial: Bool) async throws {
        let out = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: out) }
        let scannedAt = Date(timeIntervalSince1970: 1_795_994_100)
        let raw = ScanProvenance(make: "Epson", model: "FF-680W", firmwareVersion: "18.60", serialNumber: "TEST000000",
                                 scannedAt: scannedAt, resolution: 50, colorMode: "color", side: "back", software: "phastphoto")
        let folder = PrintFolder(directory: out, mode: .fast,
                                 settings: PrintPipelineSettings(duplicates: .off, enhancement: EnhancementOptions()),
                                 analyzer: FakeAnalyzer(), stamp: "S",
                                 provenance: metadata ? ScanProvenance(software: "phastphoto") : nil,
                                 keepSerialNumber: keepSerial, warmUp: false)
        await folder.add(ScannedPage(index: 0, side: .a, width: 0, height: 0, jpeg: try raw.write(to: try Scans.picture())))
        _ = await folder.finish()

        for url in [out.appending(path: "S_scan_001.jpg"), out.appending(path: "Enhanced/S_scan_001.jpg")] {
            let saved = try Data(contentsOf: url)
            let source = try #require(CGImageSourceCreateWithData(saved as CFData, nil))
            let props = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
            let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
            let comment = exif[kCGImagePropertyExifUserComment] as? String ?? ""
            let read = try #require(ScanProvenance.read(from: saved))
            #expect(read.model == "FF-680W")
            #expect(read.firmwareVersion == "18.60")
            #expect(read.scannedAt == scannedAt)
            #expect(read.resolution == 50)
            #expect(read.serialNumber == (keepSerial ? "TEST000000" : nil))
            #expect(String(decoding: saved, as: UTF8.self).contains("TEST000000") == keepSerial)
            // the picture is rotated 90° (FakeAnalyzer): the comment gives the size as shown
            let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
            let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
            #expect(width < 360)  // cropped
            #expect(comment.contains("50 dpi, color, picture side, \(height) x \(width) px"), "\(comment)")
            #expect(!comment.contains("back side") && !comment.contains("360 x 240"))
        }
    }

    /// A raw whose only metadata is a serial number: nothing the folder reads as provenance.
    static func serialOnly(_ jpeg: Data) throws -> Data {
        let metadata = CGImageMetadataCreateMutable()
        CGImageMetadataSetValueWithPath(metadata, nil, "exifEX:BodySerialNumber" as CFString, "TEST000000" as CFString)
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil)), out = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil))
        try #require(CGImageDestinationCopyImageSource(destination, source, [kCGImageDestinationMetadata: metadata] as CFDictionary, nil))
        #expect(ScanProvenance.read(from: out as Data) == nil)
        return out as Data
    }

    static func hasSerial(_ data: Data) -> Bool { data.range(of: Data("TEST000000".utf8)) != nil }

    /// That raw's serial reaches the front, back and enhanced copy only with `--metadata-serial`.
    @Test(arguments: [(false, false), (true, false), (true, true), (false, true)])
    func aSerialAloneStaysOutOfTheCopies(metadata: Bool, keepSerial: Bool) async throws {
        let out = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: out) }
        let folder = PrintFolder(directory: out, mode: .both,
                                 settings: PrintPipelineSettings(duplicates: .off, enhancement: EnhancementOptions()),
                                 analyzer: FakeAnalyzer(), stamp: "S",
                                 provenance: metadata ? ScanProvenance(software: "phastphoto") : nil,
                                 keepSerialNumber: keepSerial, warmUp: false, log: { _ in })
        await folder.add(ScannedPage(index: 0, side: .a, width: 0, height: 0, jpeg: try Self.serialOnly(Scans.stampedBack())))
        await folder.add(ScannedPage(index: 0, side: .b, width: 0, height: 0, jpeg: try Self.serialOnly(Scans.picture())))
        #expect(await folder.finish() == PrintFolder.Totals(prints: 1, picturesSaved: 1, backsSaved: 1))
        for name in ["S_scan_001.jpg", "S_scan_001_back.jpg", "Enhanced/S_scan_001.jpg"] {
            let saved = try Data(contentsOf: out.appending(path: name))
            #expect(Self.hasSerial(saved) == keepSerial, "\(name)")
        }
    }

    /// Fails the removals whose numbers (from 0) are given, with an error that would give the serial away.
    private static func failing(_ failures: Set<Int>) -> @Sendable (Data) throws -> Data {
        struct Failure: LocalizedError { var errorDescription: String? { "couldn't remove TEST000000" } }
        let calls = OSAllocatedUnfairLock(initialState: 0)
        return { data in
            let call = calls.withLock { $0 += 1; return $0 - 1 }
            if failures.contains(call) { throw Failure() }
            return try ScanProvenance.removingSerialNumber(from: data)
        }
    }

    /// A file the serial can't be taken out of isn't saved. It is counted and reported without the serial, the raw scan
    /// and the files already there are left alone, and the next print is processed.
    @Test func aFileThatCannotBeClearedIsNotSaved() async throws {
        let out = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: out) }
        let raw = out.appending(path: "raw.jpeg"), existing = out.appending(path: "S_scan_001.jpg")
        let scan = try Self.serialOnly(Scans.picture())
        try scan.write(to: raw)
        try Data("keep me".utf8).write(to: existing)
        let log = Log()
        let folder = PrintFolder(directory: out, mode: .fast, settings: PrintPipelineSettings(duplicates: .off),
                                 analyzer: FakeAnalyzer(), stamp: "S", warmUp: false, removeSerialNumber: Self.failing([0]),
                                 log: log.append)
        for index in 0 ... 1 {
            await folder.add(ScannedPage(index: index, side: .a, width: 0, height: 0, jpeg: try Data(contentsOf: raw)))
        }
        let totals = await folder.finish()
        #expect(totals == PrintFolder.Totals(prints: 2, picturesSaved: 1, withheld: 1))
        #expect(names(in: out) == ["S_scan_001.jpg", "S_scan_002.jpg", "raw.jpeg"])
        #expect(try Data(contentsOf: existing) == Data("keep me".utf8))
        #expect(try Data(contentsOf: raw) == scan)
        #expect(!Self.hasSerial(try Data(contentsOf: out.appending(path: "S_scan_002.jpg"))))
        #expect(log.lines.prefix(2) == ["print 1: nothing saved",
                                        "print 1: warning: picture not saved: couldn't remove the scanner's serial number from it"])
        #expect(!log.lines.contains { $0.contains("TEST000000") })
        #expect(summary(totals) == "2 prints: 1 picture and 0 backs saved, 0 sides skipped, 1 file not saved (serial number)")
    }

    /// `--metadata` stamps a file that is already clear of the serial. If that can't be checked again, the file is saved as
    /// it was before the stamp.
    @Test func aStampThatCannotBeCheckedIsLeftOut() async throws {
        let out = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: out) }
        let log = Log()
        let folder = PrintFolder(directory: out, mode: .fast, settings: PrintPipelineSettings(duplicates: .off),
                                 analyzer: FakeAnalyzer(), stamp: "S", provenance: ScanProvenance(software: "phastphoto"),
                                 warmUp: false, removeSerialNumber: Self.failing([1]), log: log.append)
        await folder.add(ScannedPage(index: 0, side: .a, width: 0, height: 0, jpeg: try Self.serialOnly(Scans.picture())))
        #expect(await folder.finish() == PrintFolder.Totals(prints: 1, picturesSaved: 1))
        let saved = try Data(contentsOf: out.appending(path: "S_scan_001.jpg"))
        #expect(!Self.hasSerial(saved))
        #expect(!saved.contains(Data("phastphoto".utf8)))
        #expect(log.lines.first == "note: couldn't write the scan metadata")
        #expect(!log.lines.contains { $0.contains("TEST000000") })
    }

    /// Without --metadata, a raw that carries no provenance gets none added.
    @Test func unstampedRawsStayUnstamped() async throws {
        let out = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: out) }
        let folder = PrintFolder(directory: out, mode: .fast, settings: PrintPipelineSettings(duplicates: .off),
                                 analyzer: FakeAnalyzer(), stamp: "S", warmUp: false)
        await folder.add(ScannedPage(index: 0, side: .a, width: 0, height: 0, jpeg: try Scans.picture()))
        _ = await folder.finish()
        let saved = try Data(contentsOf: out.appending(path: "S_scan_001.jpg"))
        #expect(ScanProvenance.read(from: saved) == nil)
        let props = CGImageSourceCopyPropertiesAtIndex(CGImageSourceCreateWithData(saved as CFData, nil)!, 0, nil) as? [CFString: Any]
        #expect((props?[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifUserComment] == nil)
    }

    /// The scan loop's stamp: sides labelled as the mode reads them, and a page that can't be stamped is kept as
    /// sent (an error there would cancel the scan mid-page).
    @Test func scanStampNeverFails() throws {
        let provenance = ScanProvenance(make: "Epson", model: "FF-680W", resolution: 300, software: "phastphoto")
        let now = Date(timeIntervalSince1970: 1_795_994_100)
        let jpeg = try Scans.picture()
        for (mode, side, documents, expected) in [(SideMode.fast, ScanSide.a, false, "picture"), (.both, .a, false, "back"),
                                                  (.both, .b, false, "picture"), (.back, .a, false, "back"),
                                                  (.both, .a, true, "front"), (.both, .b, true, "back")] {
            let page = ScanStamp.page(ScannedPage(index: 0, side: side, width: 360, height: 240, jpeg: jpeg),
                                      provenance: provenance, info: nil, includeSerial: false, mode: mode, documents: documents,
                                      now: now, log: { _ in })
            #expect(page.side == side)
            let read = try #require(ScanProvenance.read(from: page.jpeg))
            #expect(read.scannedAt == now)
            #expect(read.model == "FF-680W")
            let exif = CGImageSourceCopyPropertiesAtIndex(CGImageSourceCreateWithData(page.jpeg as CFData, nil)!, 0, nil)
                .flatMap { ($0 as? [CFString: Any])?[kCGImagePropertyExifDictionary] as? [CFString: Any] }
            #expect((exif?[kCGImagePropertyExifUserComment] as? String)?.contains("\(expected) side") == true)
        }
        let log = Log()
        let broken = ScannedPage(index: 4, side: .b, width: 1, height: 1, jpeg: Data("not a jpeg".utf8), hardwareCropped: true)
        let kept = ScanStamp.page(broken, provenance: provenance, info: nil, includeSerial: false, mode: .both, log: log.append)
        #expect(kept == broken)
        #expect(log.lines == ["note: page 5 saved without scan metadata: \(describe(PhotoMetadataError.unreadableImage))"])
        #expect(ScanStamp.page(ScannedPage(index: 0, side: .b, width: 1, height: 1, jpeg: jpeg), provenance: nil, info: nil,
                               includeSerial: false, mode: .both).jpeg == jpeg)  // no --metadata: untouched
    }

    /// A print that can't be processed is reported and counted; the next one still is processed. Nothing is
    /// ever written over an existing file.
    @Test func failuresDoNotStopTheRunAndFilesAreNotOverwritten() async throws {
        let out = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: out) }
        let existing = out.appending(path: "S_scan_002.jpg")
        try Data("keep me".utf8).write(to: existing)
        let log = Log()
        let folder = PrintFolder(directory: out, mode: .fast, settings: PrintPipelineSettings(duplicates: .off),
                                 analyzer: FakeAnalyzer(), stamp: "S", warmUp: false, log: log.append)
        await folder.add(ScannedPage(index: 0, side: .a, width: 0, height: 0, jpeg: Data("not a jpeg".utf8)))
        await folder.add(ScannedPage(index: 1, side: .a, width: 0, height: 0, jpeg: try Scans.picture()))
        let totals = await folder.finish()
        #expect(totals.failed == 1)
        #expect(totals.picturesSaved == 1)
        #expect(log.lines.first?.hasPrefix("print 1: processing failed") == true)
        #expect(try Data(contentsOf: existing) == Data("keep me".utf8))
        #expect(names(in: out) == ["S_scan_002-2.jpg", "S_scan_002.jpg"])
    }

    /// `scan --process`: pages go through the raw spool (fast mode relabels A as B in the file name) and still
    /// reach the pipeline with the side the scanner sent. A back waiting at the end of a stack is processed then.
    @Test(arguments: [SideMode.fast, .picture, .both])
    func processingQueueKeepsTheScannersSides(mode: SideMode) async throws {
        let out = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: out) }
        let spool = RawSpool(directory: out.appending(path: "raw"), mode: mode, stamp: "S")
        let folder = PrintFolder(directory: out, mode: mode, settings: PrintPipelineSettings(duplicates: .off),
                                 analyzer: FakeAnalyzer(backText: "Mom 1986"), stamp: "S", warmUp: false, log: { _ in })
        let queue = ProcessingQueue(spool: StackedSpool(spool), folder: folder)
        if let backSide = mode.backSide { _ = try queue.add(ScannedPage(index: 0, side: backSide, width: 0, height: 0, jpeg: try Scans.stampedBack())) }
        _ = try queue.add(ScannedPage(index: 0, side: mode.pictureSide!, width: 0, height: 0, jpeg: try Scans.picture()))
        if mode.duplex { _ = try queue.add(ScannedPage(index: 1, side: .a, width: 0, height: 0, jpeg: try Scans.stampedBack())) }
        queue.endOfStack()
        let totals = await queue.finish()

        #expect(totals.picturesSaved == 1)
        #expect(totals.failed == 0)
        let raw = names(in: out.appending(path: "raw"))
        switch mode {
        case .fast:
            #expect(raw == ["S_scan_001.jpg"])
            #expect(totals.prints == 1)
        case .picture:
            // the backs are spooled for reading but not saved; the lone back of print 2 is a print of its own
            #expect(raw == ["S_scan_001.jpg", "S_scan_001_back.jpg", "S_scan_002_back.jpg"])
            #expect(totals == PrintFolder.Totals(prints: 2, picturesSaved: 1, backsSaved: 0, skipped: 0, duplicates: 0, failed: 0))
            let md = try PhotoMetadata.read(from: Data(contentsOf: out.appending(path: "S_scan_001.jpg")))
            #expect(md.description == "Written on back: Mom 1986")
        default:
            #expect(totals.backsSaved == 2)
        }
    }

    /// Raws from a default scan are hardware-cropped: `process` passes that on unless told to crop in software.
    @Test func rawPagesAreHardwareCroppedByDefault() throws {
        let out = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: out) }
        let url = out.appending(path: "20261127-101500_scan_001.jpg")
        try Scans.picture().write(to: url)
        let item = RawScanFiles.Print(picture: url, back: nil)
        #expect(try RawScanFiles.pages(of: item, index: 0, mode: .fast).map(\.hardwareCropped) == [true])
        #expect(try RawScanFiles.pages(of: item, index: 0, mode: .fast, hardwareCropped: false).map(\.hardwareCropped) == [false])
        // a raw the feeder's full 8.5 in wide (600 dpi on firmware 18.60) was not cut, so it gets software crop
        let wide = out.appending(path: "20261127-101500_scan_002.jpg")
        try RGBImage(width: 2550, height: 8) { _, _ in RGB(176, 172, 165) }.jpegData(quality: 0.5).write(to: wide)
        #expect(try RawScanFiles.pages(of: .init(picture: wide, back: nil), index: 0, mode: .fast).map(\.hardwareCropped) == [false])
        let spooled = try RawSpool(directory: out, mode: .fast, stamp: "S")
            .write(ScannedPage(index: 0, side: .a, width: 0, height: 0, jpeg: Data("x".utf8), hardwareCropped: true))
        #expect(spooled.hardwareCropped)
    }

    /// Fast mode's raw picture (relabelled B in its name) goes back to the pipeline as side A, as the scanner sent it.
    @Test func fastRawPicturesAreSideA() throws {
        let out = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: out) }
        let url = out.appending(path: "20261127-101500_scan_001.jpg")
        try Scans.picture().write(to: url)
        let pages = try RawScanFiles.pages(of: RawScanFiles.Print(picture: url, back: nil), index: 0, mode: .fast)
        #expect(pages.map(\.side) == [.a])
    }

    /// A watch's stacks each start at page index 0: their raw names continue the numbering instead of
    /// colliding, so they stay in scan order for `process`.
    @Test func stacksContinueTheRawNumbering() throws {
        let out = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: out) }
        let spool = StackedSpool(RawSpool(directory: out, mode: .picture, stamp: "S"))
        let jpeg = Data("x".utf8)
        for _ in 0 ..< 2 {
            for index in 0 ..< 2 {
                _ = try spool.write(ScannedPage(index: index, side: .a, width: 0, height: 0, jpeg: jpeg))
                _ = try spool.write(ScannedPage(index: index, side: .b, width: 0, height: 0, jpeg: jpeg))
            }
            spool.endOfStack()
        }
        spool.endOfStack()  // an empty stack doesn't skip numbers
        _ = try spool.write(ScannedPage(index: 0, side: .b, width: 0, height: 0, jpeg: jpeg))
        #expect(names(in: out) == ["S_scan_001.jpg", "S_scan_001_back.jpg", "S_scan_002.jpg", "S_scan_002_back.jpg",
                                   "S_scan_003.jpg", "S_scan_003_back.jpg", "S_scan_004.jpg", "S_scan_004_back.jpg",
                                   "S_scan_005.jpg"])
    }

    @Test func documentStacksKeepFrontsAndBlankBacks() throws {
        let out = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: out) }
        let spool = StackedSpool(RawSpool(directory: out, prefix: "document", mode: .both, stamp: "S", frontSide: .a))
        let front = try Scans.picture()
        let back = try Scans.blankBack()
        for number in 1...2 {
            for (side, jpeg, suffix) in [(ScanSide.a, front, ""), (.b, back, "_back")] {
                let page = ScannedPage(index: 0, side: side, width: 360, height: 240, jpeg: jpeg)
                let saved = try spool.write(page)
                #expect(saved.side == side)
                #expect(saved.url.lastPathComponent == "S_document_00\(number)\(suffix).jpg")
                #expect(try Data(contentsOf: saved.url) == jpeg)
            }
            spool.endOfStack()
        }
        #expect(names(in: out).count == 4)
    }

    /// A raw file that can't be read still takes its print number and counts as failed; a run that processed
    /// nothing leaves no duplicate cache.
    @Test func unreadablePrintsKeepTheNumbering() async throws {
        let out = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: out) }
        let log = Log()
        let folder = PrintFolder(directory: out, mode: .fast, settings: PrintPipelineSettings(),
                                 analyzer: FakeAnalyzer(), stamp: "S", warmUp: false, log: log.append)
        await folder.recordFailure("couldn't read x")
        await folder.add(ScannedPage(index: 1, side: .a, width: 0, height: 0, jpeg: try Scans.picture()))
        let totals = await folder.finish()
        #expect(totals == PrintFolder.Totals(prints: 2, picturesSaved: 1, backsSaved: 0, skipped: 0, duplicates: 0, failed: 1))
        #expect(names(in: out) == ["S_scan_002.jpg"])
        #expect(log.lines.first == "print 1: couldn't read x")

        let empty = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: empty) }
        let idle = PrintFolder(directory: empty, mode: .fast, settings: PrintPipelineSettings(), analyzer: FakeAnalyzer(),
                               stamp: "S", warmUp: false, log: { _ in })
        #expect(await idle.finish() == PrintFolder.Totals())
        #expect(!FileManager.default.fileExists(atPath: empty.appending(path: PrintFolder.duplicateCache).path))
    }

    /// `process`: raw files written by the spool are paired again and processed like the live scan.
    @Test func rawFilesRoundTripThroughTheSpoolNames() async throws {
        let out = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: out) }
        let rawFolder = out.appending(path: "raw")
        let spool = RawSpool(directory: rawFolder, mode: .picture, stamp: "20261127-101500")
        for index in 0 ..< 2 {
            _ = try spool.write(ScannedPage(index: index, side: .a, width: 0, height: 0, jpeg: try Scans.stampedBack()))
            _ = try spool.write(ScannedPage(index: index, side: .b, width: 0, height: 0, jpeg: try Scans.picture(seed: index)))
        }
        let (prints, ignored) = RawScanFiles.prints(in: try RawScanFiles.jpegs(at: [rawFolder.path]), mode: .picture)
        #expect(ignored.isEmpty)
        #expect(prints.count == 2)
        let pages = try RawScanFiles.pages(of: prints[0], index: 0, mode: .picture)
        #expect(pages.map(\.side) == [.a, .b])
        #expect(pages.map(\.width) == [360, 360])

        let folder = PrintFolder(directory: out, mode: .picture, settings: PrintPipelineSettings(),
                                 analyzer: FakeAnalyzer(backText: "Grandma 1975"), stamp: "P", warmUp: false, log: { _ in })
        for (index, item) in prints.enumerated() {
            for page in try RawScanFiles.pages(of: item, index: index, mode: .picture) { await folder.add(page) }
            await folder.endOfStack()
        }
        let totals = await folder.finish()
        #expect(totals == PrintFolder.Totals(prints: 2, picturesSaved: 2, backsSaved: 0, skipped: 0, duplicates: 0, failed: 0))
        #expect(names(in: out) == ["P_scan_001.jpg", "P_scan_002.jpg", "raw"])
        #expect(try PhotoMetadata.read(from: Data(contentsOf: out.appending(path: "P_scan_002.jpg"))).date == "1975-01-01")
    }
}

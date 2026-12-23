import Foundation
import PhastPhotoProtocol

/// A print in the simulated feeder: the JPEG of each side as the scanner would send it.
public struct SimulatedPrint: Sendable {
    /// Side B, the picture (photos load face up). Nil for a single-sided scan, which reads only side A.
    public var picture: Data?
    /// Side A, the back of the print; the scanner sends it first.
    public var back: Data
    /// The size the scanner reports: the width, the height it was asked for (in `#pst`, and in the JPEG it sends)
    /// and the height where the paper ended (`#pen`).
    public var width: Int
    public var requestedHeight: Int
    public var height: Int

    /// A print scanned on both sides.
    public init(picture: Data, back: Data, width: Int = 2550, requestedHeight: Int = 10800, height: Int = 1200) {
        self.init(sideA: back, sideB: picture, width: width, requestedHeight: requestedHeight, height: height)
    }

    /// A single-sided scan: side A only (the print lies face down).
    public init(singleSided sideA: Data, width: Int = 2550, requestedHeight: Int = 10800, height: Int = 1200) {
        self.init(sideA: sideA, sideB: nil, width: width, requestedHeight: requestedHeight, height: height)
    }

    /// A print of placeholder data (``fakeScanJPEG(width:requestedHeight:filler:seed:)``), for tests that never
    /// decode the pages.
    public static func placeholder(duplex: Bool = true, seed: UInt8 = 0) -> SimulatedPrint {
        SimulatedPrint(sideA: fakeScanJPEG(seed: seed), sideB: duplex ? fakeScanJPEG(seed: seed &+ 1) : nil,
                       width: 2550, requestedHeight: 10800, height: 1200)
    }

    init(sideA: Data, sideB: Data?, width: Int, requestedHeight: Int, height: Int) {
        back = sideA
        picture = sideB
        self.width = width
        self.requestedHeight = requestedHeight
        self.height = height
    }
}

extension SimulatedScanner {
    /// Puts `prints` in the feeder, replacing what was there: the next scan sends them in order, each side as a real
    /// FF-680W does (`#pst` with the JPEG, then `#pen` with the height where the paper ended; side A before side B;
    /// `#lft` on the last side of the stack). The status says ready.
    public func load(prints: [SimulatedPrint]) {
        var replies: [Reply] = []
        for (index, print) in prints.enumerated() {
            let sides = [("A", Optional(print.back)), ("B", print.picture)].compactMap { side, data in data.map { (side, $0) } }
            for (position, (side, jpeg)) in sides.enumerated() {
                let last = index == prints.count - 1 && position == sides.count - 1
                replies.append(Reply(fields: "#pst\(Self.number(print.width))d000\(Self.number(print.requestedHeight))#typIMG\(side)",
                                     body: jpeg))
                replies.append(Reply(fields: "#pen\(Self.number(print.width))\(Self.number(print.height))\(last ? "#lftd000" : "")#typIMG\(side)"))
            }
        }
        imageReplies = replies
        statusBody = Data()
    }

    /// Lays a page on the glass (side A of `print`), for the next ``ScanSettings/glass`` scan: a wait while the carriage
    /// moves, then `#pst` with the JPEG, then `#pen`. The feeder and the status stay as they are.
    public func placeOnGlass(_ print: SimulatedPrint = .init(singleSided: fakeScanJPEG(width: 2544, requestedHeight: 3510),
                                                             width: 2544, requestedHeight: 3510, height: 3510)) {
        glassReplies = [
            Reply(fields: ""),
            Reply(fields: "#pst\(Self.number(print.width))d000\(Self.number(print.requestedHeight))#typIMGA", body: print.back),
            Reply(fields: "#pen\(Self.number(print.width))\(Self.number(print.height))#typIMGA"),
        ]
    }

    /// Someone presses cancel on the scanner while the page on the glass is being read.
    public func cancelGlassScan() {
        glassReplies = glassReplies.dropLast() + [Reply(fields: "#atnCAN ")]
    }

    /// An empty feeder (`STAT` answers `#ERRADF PE  `, as hardware does), or a ready one.
    public func setFeederEmpty(_ empty: Bool = true) {
        statusBody = empty ? Data("#ERRADF PE  ".utf8) : Data()
        if empty { imageReplies = [] }
    }

    /// `i0002550`: ESC/I-2's 7-digit decimal.
    static func number(_ value: Int) -> String {
        let digits = String(value)
        return "i" + String(repeating: "0", count: max(0, 7 - digits.count)) + digits
    }
}

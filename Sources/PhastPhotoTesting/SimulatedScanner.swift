import Foundation
import PhastPhotoProtocol
import PhastPhotoScanner

/// An in-memory ESC/I-2 scanner (an FF-680W, or a printer with a glass) for tests, the package's own and an app's: no hardware, no network.
/// It keeps the reply rules in docs/PROTOCOL.md that a real scanner punishes: a 64-byte header per command, bodies
/// pulled with empty requests, never more than was asked for. Break one and the exchange throws a ``Violation``
/// where a real scanner would hang or jam. Extend it when hardware teaches a new rule.
///
/// ```swift
/// let scanner = SimulatedScanner()
/// await scanner.load(prints: [.init(picture: myJPEG, back: myBackJPEG)])
/// let session = ScannerSession(transport: SimulatedTransport(scanner: scanner))
/// ```
///
/// ``load(prints:)``, ``setFeederEmpty(_:)`` and ``placeOnGlass(_:)`` cover most app tests; the stored properties below script it reply by
/// reply.
public actor SimulatedScanner {
    /// One reply to `IMG `: the header's fields (such as `#psti0002550d000i0010800#typIMGA`) and a body.
    public struct Reply: Sendable {
        public var fields: String
        public var body: Data

        public init(fields: String, body: Data = Data()) {
            self.fields = fields
            self.body = body
        }
    }

    /// What the client did that a real scanner does not forgive.
    public enum Violation: Error, Sendable {
        case notInCommandMode
        case wrongMode
        /// A command asked for more than the 64-byte header: a real scanner never answers and stays locked.
        case wouldHang(replyLength: Int)
        case bodyNotRead
        case malformedRequest
        /// `IMG ` after the `#pen` of a glass scan. What a real scanner does then isn't known; SANE never asks.
        case glassScanEnded
    }

    /// Whose `INFO` and `CAPA` to answer with.
    public enum Device: Sendable {
        case ff680w
        /// A flatbed printer with no feeder, as it answered on 24 Dec 2026 (docs/PROTOCOL.md). Its scan replies are
        /// modelled on SANE's code: no glass scan has been seen on hardware.
        case et2710
    }

    public var infoBody = Data(("#ADFTYPEFEED#ADFDPLX1SCN#ADFALGNCNTR#ADFAREAd850i0001550"
        + "#ADFAMINd200d200#ADFAMAXd850i0024000#IMXi0065535i0065535#PRDh007FF-680W").utf8) + Data([0])
    public var capabilitiesBody = Data(("#COLC024M008R008G008B008#FMTJPG #ADFDPLXCRP PEDTSKEWDFL1DFL3"
        + "#JPGRANGd001d100#GMMUG10UG18#CRPRANGi-000020i0000020"
        + "#RSMLISTd050d075d100d150d200d240d300d360d400d600#RSSLISTd050d075d100d150d200d240d300d360d400d600").utf8)
    public var statusBody = Data()
    public var maintenanceInfo = Data("#ADFRKITi0200000#ADFrkiti0198000".utf8)
    public var maintenanceCapabilities = Data("#SAVRANGd001d120#POFLISTd000d030d060d120d240d480d720#ADFRKITx0000000xFFFFFFF".utf8)
    public var maintenanceResults = Data("#ADFSCNTi0000002#ADFDCNTi0000003#ADFRKITi0000005#SAVd010#POFd000".utf8)
    /// Fields in the `STAT` reply header, such as `#nrdBUSY`.
    public var statusHeaderFields = ""
    public var acceptsBlockSize = true
    /// How many `INFO`s to answer with `#nrdBUSY` and no body first, like a scanner that is still waking.
    public var busyInfoReplies = 0
    /// After a scan, report an empty feeder until the client leaves ESC/I-2 mode and enters it again, like the
    /// ES-60W (SANE issue 841).
    public var needsRestartAfterScan = false
    private var restartNeeded = false
    /// The rest of the replies to `IMG ` for a scan of the glass (``placeOnGlass(_:)``).
    var glassReplies: [Reply] = []
    private var scansGlass = false
    /// Replies to `IMG `, in order; `INVD` once they run out (unless ``feedsForever``).
    public var imageReplies: [Reply] = []
    /// Answer `IMG ` with empty replies forever, like a print stuck feeding.
    public var feedsForever = false
    /// Largest body chunk per read, to exercise multi-read bodies.
    public var maxChunk = Int.max

    /// Every command the client sent, in order (`INFO`, `PARA`, `IMG `, `CAN `, `FIN `, ...).
    public private(set) var commands: [String] = []
    /// The parameter block of each `PARA`.
    public private(set) var parameterBlocks: [Data] = []
    /// True once the transport was closed.
    public private(set) var closed = false
    private var pendingBody = Data()
    private enum Mode { case control, maintenance }
    private var mode: Mode?

    public init(_ device: Device = .ff680w) {
        guard device == .et2710 else { return }
        infoBody = Data(("#FB ALGNLEFT#FB AREAd850i0001170#FB RESOi0001200#IMXi0065535i0065535"
            + "#PRDh010PID 1143        #VERh008FB  1.08#DSZi0001536").utf8)
        capabilitiesBody = Data(("#FB RSMSLISTd075d150d300d600i0001200#COLLISTC024M001M008#FMTLISTRAW JPG #JPGRANGd001d100"
            + "#THRRANGd000d255#GMMLISTUG10UG18#GMTLISTRED GRN BLU MONO#CMXLISTUNITUM08#RSMLISTd075d150d300d600i0001200#RSSLISTd075d150d300d400d600i0001200i0002400").utf8)
    }

    /// Changes several properties in one step: `await scanner.configure { $0.feedsForever = true }`.
    public func configure(_ change: @Sendable (isolated SimulatedScanner) -> Void) { change(self) }

    public func markClosed() {
        closed = true
        mode = nil
    }

    public func handle(_ data: Data, replyLength: Int) throws -> Data {
        if data == ESCI2.enterCommandMode || data == ESCI2.enterMaintenanceMode {
            guard mode == nil, replyLength == 1 else { throw Violation.wrongMode }
            mode = data == ESCI2.enterCommandMode ? .control : .maintenance
            return Data([ESCI2.acknowledge])
        }
        guard let mode else { throw Violation.notInCommandMode }
        if data.isEmpty {
            let n = min(replyLength, maxChunk, pendingBody.count)
            let chunk = Data(pendingBody.prefix(n))
            pendingBody.removeFirst(n)
            return chunk
        }
        guard replyLength == ESCI2.replyHeaderLength else { throw Violation.wouldHang(replyLength: replyLength) }
        guard pendingBody.isEmpty else { throw Violation.bodyNotRead }
        let bytes = [UInt8](data)
        guard bytes.count >= 12, let length = Int(String(decoding: bytes[5 ..< 12], as: UTF8.self), radix: 16),
              bytes.count == 12 + length else { throw Violation.malformedRequest }
        let command = String(decoding: bytes[0 ..< 4], as: UTF8.self)
        let parameters = Data(bytes[12...])
        commands.append(command)

        var name = command
        let reply: Reply
        if command == "FIN " {
            self.mode = nil
            restartNeeded = false
        }
        if mode == .maintenance {
            guard parameters.isEmpty || command == "PARA" else { throw Violation.wrongMode }
            switch command {
            case "INFO": pendingBody = maintenanceInfo
            case "CAPA": pendingBody = maintenanceCapabilities
            case "RESA": pendingBody = maintenanceResults
            case "PARA":
                parameterBlocks.append(parameters)
                let accepted = applyMaintenance(parameters)
                return Self.header(command, bodyLength: 0, fields: accepted ? "#parOK  " : "#parFAIL")
            case "FIN ": break
            default: name = "INVD"
            }
            return Self.header(name, bodyLength: pendingBody.count, fields: "")
        }
        switch command {
        case "INFO" where busyInfoReplies > 0:
            busyInfoReplies -= 1
            reply = Reply(fields: "#nrdBUSY")
        case "INFO": reply = Reply(fields: "", body: infoBody)
        case "CAPA": reply = Reply(fields: "", body: capabilitiesBody)
        case "STAT" where restartNeeded: reply = Reply(fields: "", body: Data("#ERRADF PE  ".utf8))
        case "STAT": reply = Reply(fields: statusHeaderFields, body: statusBody)
        case "PARA":
            parameterBlocks.append(parameters)
            let hasBlockSize = parameters.range(of: Data("#BSZ".utf8)) != nil
            scansGlass = parameters.starts(with: Data("#FB ".utf8))
            let source = scansGlass ? "FB " : "ADF"
            // `#FB ` takes no flags, and a scanner can't scan from what it doesn't have
            guard ESCI2Fields(parsing: infoBody).contains(source),
                  !scansGlass || ESCI2Fields(parsing: parameters).first(source) == [] else {
                return Self.header(name, bodyLength: 0, fields: "#parFAIL#" + source)
            }
            reply = Reply(fields: hasBlockSize && !acceptsBlockSize ? "#parFAIL#BSZ" : "#parOK  ")
        case "TRDT":
            restartNeeded = needsRestartAfterScan && !scansGlass
            reply = Reply(fields: "")
        case "CAN ", "FIN ": reply = Reply(fields: "")
        case "IMG " where scansGlass:
            guard !glassReplies.isEmpty else { throw Violation.glassScanEnded }
            reply = glassReplies.removeFirst()
        case "IMG ":
            if !imageReplies.isEmpty {
                reply = imageReplies.removeFirst()
            } else if feedsForever {
                reply = Reply(fields: "")
            } else {
                name = "INVD"
                reply = Reply(fields: "")
            }
        default:
            name = "INVD"
            reply = Reply(fields: "")
        }
        pendingBody = reply.body
        return Self.header(name, bodyLength: reply.body.count, fields: reply.fields)
    }

    /// Accept one maintenance field at a time and preserve all unrelated RESA fields.
    private func applyMaintenance(_ block: Data) -> Bool {
        let key: String
        if block == Data("#ADFRKITx0000000".utf8) {
            key = "#ADFRKIT"
        } else {
            guard block.count == 8, block[4] == UInt8(ascii: "d"),
                  block.suffix(3).allSatisfy({ (48...57).contains($0) }),
                  let minutes = Int(String(decoding: block.suffix(3), as: UTF8.self)) else { return false }
            key = String(decoding: block.prefix(4), as: UTF8.self)
            switch key {
            case "#SAV" where (1...120).contains(minutes): break
            case "#POF" where [0, 30, 60, 120, 240, 480, 720].contains(minutes): break
            default: return false
            }
        }
        guard let tag = maintenanceResults.range(of: Data(key.utf8)) else { return false }
        let end = maintenanceResults[tag.upperBound...].firstIndex(of: UInt8(ascii: "#")) ?? maintenanceResults.endIndex
        maintenanceResults.replaceSubrange(tag.lowerBound..<end, with: block)
        return true
    }

    /// A 64-byte reply header: the command, the body's length, the fields, padded with `#---`.
    public static func header(_ command: String, bodyLength: Int, fields: String) -> Data {
        let digits = String(bodyLength, radix: 16, uppercase: true)
        let hex7 = { (_: Int) in String(repeating: "0", count: max(0, 7 - digits.count)) + digits }
        var s = command + "x" + hex7(bodyLength) + fields
        while s.utf8.count < ESCI2.replyHeaderLength { s += "#---" }
        precondition(s.utf8.count == ESCI2.replyHeaderLength)
        return Data(s.utf8)
    }
}

/// Talks to a ``SimulatedScanner`` directly, like Wi-Fi does: chunks sent together.
public struct SimulatedTransport: ScannerTransport {
    public let maintenanceModeDelay: Duration? = .zero
    public let scanner: SimulatedScanner
    public var pollInterval: Duration

    public init(scanner: SimulatedScanner, pollInterval: Duration = .zero) {
        self.scanner = scanner
        self.pollInterval = pollInterval
    }

    public func open() async throws {}

    public func transfer(_ chunks: [Data], replyLength: Int) async throws -> Data {
        try await scanner.handle(chunks.reduce(into: Data()) { $0.append($1) }, replyLength: replyLength)
    }

    public func close() async { await scanner.markClosed() }
}

/// A JPEG header with the scanner's requested height in SOF0, followed by `filler` bytes of fake scan data. Enough
/// for the session and spool, which never decode; ImageIO can't open it, so give ``SimulatedPrint`` real JPEGs when
/// the test goes on to process the pages.
public func fakeScanJPEG(width: Int = 2550, requestedHeight: Int = 10800, filler: Int = 3000, seed: UInt8 = 0) -> Data {
    var d = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x04, 0x00, 0x00, 0xFF, 0xC0, 0x00, 0x0B, 0x08])
    d.append(contentsOf: [UInt8(requestedHeight >> 8), UInt8(requestedHeight & 0xFF), UInt8(width >> 8), UInt8(width & 0xFF)])
    d.append(contentsOf: [0x01, 0x01, 0x11, 0x00])
    d.append(contentsOf: (0 ..< filler).map { UInt8(truncatingIfNeeded: $0 &+ Int(seed)) })
    d.append(contentsOf: [0xFF, 0xD9])
    return d
}

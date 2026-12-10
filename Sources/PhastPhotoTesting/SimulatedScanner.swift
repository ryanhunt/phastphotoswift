import Foundation
import PhastPhotoProtocol
import PhastPhotoScanner

/// An in-memory ESC/I-2 scanner (an FF-680W) for tests, the package's own and an app's: no hardware, no network.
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
/// ``load(prints:)`` and ``setFeederEmpty(_:)`` cover most app tests; the stored properties below script it reply by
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
        /// A command asked for more than the 64-byte header: a real scanner never answers and stays locked.
        case wouldHang(replyLength: Int)
        case bodyNotRead
        case malformedRequest
    }

    public var infoBody = Data("#ADFTYPEFEED#ADFDPLX1SCN#PRDh007FF-680W".utf8) + Data([0])
    public var statusBody = Data()
    /// Fields in the `STAT` reply header, such as `#nrdBUSY`.
    public var statusHeaderFields = ""
    public var acceptsBlockSize = true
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
    private var inCommandMode = false

    public init() {}

    /// Changes several properties in one step: `await scanner.configure { $0.feedsForever = true }`.
    public func configure(_ change: @Sendable (isolated SimulatedScanner) -> Void) { change(self) }

    public func markClosed() {
        closed = true
        inCommandMode = false
    }

    public func handle(_ data: Data, replyLength: Int) throws -> Data {
        if data == ESCI2.enterCommandMode {
            inCommandMode = true
            return Data([ESCI2.acknowledge])
        }
        guard inCommandMode else { throw Violation.notInCommandMode }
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
        switch command {
        case "INFO": reply = Reply(fields: "", body: infoBody)
        case "CAPA": reply = Reply(fields: "", body: Data("#COLC024M008#FMTJPG ".utf8))
        case "STAT": reply = Reply(fields: statusHeaderFields, body: statusBody)
        case "PARA":
            parameterBlocks.append(parameters)
            let hasBlockSize = parameters.range(of: Data("#BSZ".utf8)) != nil
            reply = Reply(fields: hasBlockSize && !acceptsBlockSize ? "#parFAIL#BSZ" : "#parOK  ")
        case "TRDT", "CAN ", "FIN ": reply = Reply(fields: "")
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

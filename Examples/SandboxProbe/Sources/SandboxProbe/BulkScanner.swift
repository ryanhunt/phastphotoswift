import Foundation
import PhastPhotoProtocol

/// Bulk transfers on the scanner's interface. Each call blocks for at most `timeout` milliseconds.
protocol BulkPipes {
    func write(_ data: Data, timeout: UInt32) throws
    func read(maxLength: Int, timeout: UInt32) throws -> Data
}

/// Nothing here can hold a serial number: codes, counts and the four letters of a reply's command only.
enum ProbeError: Error, Equatable, CustomStringConvertible {
    /// An IOKit call failed.
    case system(call: String, code: Int32)
    case timedOut
    /// More came than the command's reply can be: left over from another session.
    case staleReply(bytes: Int)
    /// Another answer than the command's own: `INVD`, `UNKN`, a one-byte NAK...
    case unexpectedReply(String)
    case stillScanning
    case interrupt(String)

    var description: String {
        switch self {
        case .system(let call, let code):
            let hex = "0x" + String(UInt32(bitPattern: code), radix: 16)
            return "\(call) \(hex)" + (Self.names[UInt32(bitPattern: code)].map { " (\($0))" } ?? "")
        case .timedOut: return "timed out"
        case .staleReply(let bytes): return "\(bytes) bytes, more than the reply can be"
        case .unexpectedReply(let reply): return "unexpected reply \(reply)"
        case .stillScanning: return "a scan from another session is still running: switch the scanner off and on"
        case .interrupt(let what): return what
        }
    }

    /// The codes that tell a held interface from a refusal.
    private static let names: [UInt32: String] = [
        0xE000_02C5: "exclusive access: another program holds it", 0xE000_02E2: "not permitted",
        0xE000_02C0: "no device", 0xE000_02EB: "aborted",
    ]
}

/// ESC/I-2 commands over bulk transfers, with the rules `USBTransport` keeps (docs/PROTOCOL.md, "USB").
struct BulkScanner {
    let pipes: any BulkPipes

    /// As large as any transfer the scanner sends. Reads that could meet another session's leftovers ask for this much:
    /// a shorter one would overrun, lose the data and stall the pipe.
    static let largestReply = 1 << 20
    static let commandTimeout: UInt32 = 5000
    static let recoveryTimeout: UInt32 = 2000
    /// The usual result of the first read is that nothing comes, so it is short.
    static let probeTimeout: UInt32 = 300

    /// `FS X`. Only after ``endInterruptedScan()``.
    func enterCommandMode() throws {
        try pipes.write(ESCI2.enterCommandMode, timeout: Self.commandTimeout)
        let reply = try pipes.read(maxLength: Self.largestReply, timeout: Self.commandTimeout)
        guard reply == Data([ESCI2.acknowledge]) else { throw Self.unexpected(reply) }
    }

    /// Sends the header, then the parameter block as a transfer of its own: sent together they are never answered. Reads
    /// the reply's 64-byte header, then exactly the body length it gives.
    func command(_ command: ESCI2Command, parameters: Data = Data()) throws -> (header: ESCI2ReplyHeader, body: Data) {
        try pipes.write(command.requestHeader(parameterLength: parameters.count), timeout: Self.commandTimeout)
        if !parameters.isEmpty { try pipes.write(parameters, timeout: Self.commandTimeout) }
        let reply = try pipes.read(maxLength: Self.largestReply, timeout: Self.commandTimeout)
        guard reply.count <= ESCI2.replyHeaderLength else { throw ProbeError.staleReply(bytes: reply.count) }
        guard reply.count == ESCI2.replyHeaderLength, let header = try? ESCI2ReplyHeader(reply),
              header.command == command.rawValue else { throw Self.unexpected(reply) }
        return (header, try body(of: header, startingWith: Data(), timeout: Self.commandTimeout))
    }

    /// Ends a scan that another session left running, and says whether there was one. While it runs the scanner takes only
    /// `IMG `, `CAN ` and `FIN `: anything else, even `FS X` or a device reset, blocks USB until it is switched off and on.
    /// So this comes before the first command. Throws if the scan can't be ended; then send nothing more.
    func endInterruptedScan() throws -> Bool {
        guard isBusyWithAnotherSession() else { return false }
        for _ in 0 ..< 64 {
            guard let leftover = try? pipes.read(maxLength: Self.largestReply, timeout: Self.recoveryTimeout),
                  !leftover.isEmpty else { break }
        }
        // Keep polling until the page ends: stopping early jams the print.
        for _ in 0 ..< 64 {
            guard let header = try pollImage(timeout: Self.recoveryTimeout), !header.isInvalidCommand,
                  header.fields.contains("typ") else { break }
        }
        for command in [ESCI2Command.cancel, .finish] {
            try pipes.write(command.requestHeader(parameterLength: 0), timeout: Self.recoveryTimeout)
            _ = try pipes.read(maxLength: Self.largestReply, timeout: Self.recoveryTimeout)
        }
        guard try pollImage(timeout: Self.recoveryTimeout) == nil else { throw ProbeError.stillScanning }
        return true
    }

    /// Found out with `IMG ` alone: something left to read, `IMG ` not taken, or an ESC/I-2 answer to it. A scanner
    /// that is free answers with one byte.
    private func isBusyWithAnotherSession() -> Bool {
        if let leftover = try? pipes.read(maxLength: Self.largestReply, timeout: Self.probeTimeout), !leftover.isEmpty { return true }
        do {
            guard try pollImage(timeout: Self.probeTimeout) == nil else { return true }
        } catch {
            return true
        }
        _ = try? pipes.read(maxLength: Self.largestReply, timeout: Self.probeTimeout)  // nothing more expected; be sure
        return false
    }

    /// One `IMG ` poll with its body. `nil` if the answer has no ESC/I-2 header: the scanner isn't in command mode.
    private func pollImage(timeout: UInt32) throws -> ESCI2ReplyHeader? {
        try pipes.write(ESCI2Command.image.requestHeader(parameterLength: 0), timeout: timeout)
        let reply = try pipes.read(maxLength: Self.largestReply, timeout: timeout)
        guard reply.count >= ESCI2.replyHeaderLength,
              let header = try? ESCI2ReplyHeader(reply.prefix(ESCI2.replyHeaderLength)) else { return nil }
        _ = try body(of: header, startingWith: reply.dropFirst(ESCI2.replyHeaderLength), timeout: timeout)
        return header
    }

    private func body(of header: ESCI2ReplyHeader, startingWith start: Data, timeout: UInt32) throws -> Data {
        guard header.bodyLength <= Self.largestReply else { throw ProbeError.staleReply(bytes: header.bodyLength) }
        var body = Data(start)
        while body.count < header.bodyLength {
            let more = try pipes.read(maxLength: header.bodyLength - body.count, timeout: timeout)
            guard !more.isEmpty else { throw ProbeError.unexpectedReply("with its body cut short") }
            body += more
        }
        return body
    }

    private static func unexpected(_ reply: Data) -> ProbeError {
        if let header = try? ESCI2ReplyHeader(reply) { return .unexpectedReply(header.command) }
        if reply.count == 1 { return .unexpectedReply("0x" + String(reply[reply.startIndex], radix: 16)) }
        return .unexpectedReply("of \(reply.count) bytes")
    }
}

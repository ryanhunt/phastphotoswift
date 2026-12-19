import Foundation

/// NetScanMonitor v3 on the FF-680W. Each step needs its own TCP 1865
/// connection and lock, separate from the later ESC/I-2 image session.
/// Wire reference: https://github.com/mtheuma/epson2paperless/blob/main/src/job-control.ts
public enum FF680WJobControl: Sendable {
    /// Before answering JobList, offer the single temporary job.
    case writeJob
    /// Before answering PushScan, read the selection.
    case readJob

    /// Short (30 second) job lock. Leave the normal acquisition lock alone.
    public static var lock: ISPacket {
        var packet = ISPacket.lock()
        packet.payload.replaceSubrange(5..<7, with: [0, 30])
        return packet
    }

    public var replyLength: Int { self == .writeJob ? 0 : 8 }

    public var request: ISPacket {
        var command = Data((self == .writeJob ? "JOBW" : "JOBR").utf8)
        if self == .writeJob {
            // Fixed record, including the ten-byte UTF-16LE label. Other fields opaque.
            command.append(Data(count: 16))
            command.append(contentsOf: [1, 26, 24, 0, 0, 0, 0, 10, 0, 0])
            for byte in "Dummy".utf8 { command.append(contentsOf: [byte, 0]) }
            command.append(contentsOf: [3, 0, 0, 0, 2, 0, 0, 2, 1, 0])
        }
        var packet = ISPacket.data(command, replyLength: replyLength)
        packet.type = ISPacketType(rawValue: 0x2300)
        return packet
    }
}

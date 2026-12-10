import Foundation

/// What the scanner's buttons send on USB interrupt endpoint `0x83`: 8-byte packets, `01 01 00 00 00 00 00 00` for
/// Start and `02 00 ...` for Stop.
///
/// **Not confirmed on this scanner.** The packets are a public project's report (docs/PLAN.md 13.1), which also
/// says the first press after sleep only wakes the scanner. One hardware run (11 Dec 2026, firmware 18.60) saw no
/// packets at all, with the scanner busy with its Wi-Fi at the time. Only the first byte is read; a packet that fits
/// neither is kept whole in ``unknown(_:)`` so a hardware check can show it (`phastphoto --usb button`).
public enum ScanButtonEvent: Hashable, Sendable {
    /// The Start button.
    case start
    /// The Stop button.
    case stop
    /// A packet this package cannot name.
    case unknown(Data)

    public static let packetLength = 8

    public init(packet: Data) {
        switch packet.first {
        case 0x01 where packet.count == Self.packetLength: self = .start
        case 0x02 where packet.count == Self.packetLength: self = .stop
        default: self = .unknown(Data(packet))
        }
    }
}

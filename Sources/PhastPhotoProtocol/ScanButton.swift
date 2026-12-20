import Foundation

/// Button reports on USB interrupt endpoint `0x83`. Windows, macOS and iPadOS confirmed the exact FF-680W Start report,
/// `01 01 00 00 00 00 00 00`. A press after sleep only wakes the scanner.
/// The reported Stop format (`02 00 ...`) still needs an FF-680W hardware check during a scan.
public enum ScanButtonEvent: Hashable, Sendable {
    /// The Start button.
    case start
    /// The Stop button.
    case stop
    /// A packet this package cannot name.
    case unknown(Data)

    public static let packetLength = 8
    private static let startPacket = Data([0x01, 0x01, 0, 0, 0, 0, 0, 0])

    public init(packet: Data) {
        if packet == Self.startPacket {
            self = .start
        } else if packet.count == Self.packetLength, packet.first == 0x02 {
            self = .stop
        } else {
            self = .unknown(Data(packet))
        }
    }
}

import Foundation
import PhastPhotoProtocol

public enum ScannerError: Error, Sendable, LocalizedError {
    /// Another client holds the scanner: it said so, or turned the lock down. If nothing else is scanning, a previous
    /// session didn't release it: switch the scanner off and on. A scanner that doesn't answer is ``timedOut`` instead.
    ///
    /// `holder` is that client's network address, if the scanner gave it. Keep it private: ``errorDescription`` leaves it
    /// out, but describing the error itself doesn't.
    case busy(holder: String?)
    case connectionFailed(String)
    case connectionClosed
    case notConnected
    case timedOut
    case unexpectedPacket(type: UInt16)
    case didNotEnterCommandMode
    case maintenanceUnavailable
    /// `STAT` reported an error before the scan: feeder empty, jam, ...
    case notReady(ScannerStatus)
    case settingsRejected(ESCI2Fields)
    /// An `#err` token during the scan.
    case scanFailed(ESCI2Fields)
    /// Someone cancelled the scan on the scanner itself (`#atnCAN `).
    case cancelledOnScanner
    /// The scanner sent nothing for this long while a scan was running.
    case noData(Duration)
    /// A body read returned no bytes before the body was complete.
    case emptyReply
    /// The session is still opening, or a scan is running: whichever it is owns the session until it ends. From a
    /// transport: another call is still claiming the scanner.
    case sessionBusy
    /// The device answered `INFO` with a model the session doesn't accept (or none): by default, one not in
    /// `ScannerModel.all`.
    case unsupportedModel(String?)
    case fastFotoRequiresFF680W
    /// `INFO` lists no document feeder (an all-in-one with only a flatbed): scan with ``ScanSettings/glass``.
    case noDocumentFeeder(String?)
    /// `INFO` lists no flatbed, and the scan asked for the glass.
    case noGlass(String?)

    public var errorDescription: String? {
        switch self {
        case .busy:
            "The scanner is in use by another client. If nothing else is scanning, a previous session didn't release it: "
                + "switch the scanner off and on."
        case .connectionFailed(let reason):
            "Couldn't connect to the scanner: \(reason)" + (reason.last.map { ".?!".contains($0) } == true ? "" : ".")
        case .connectionClosed: "The scanner closed the connection."
        case .notConnected: "The scanner isn't connected."
        case .timedOut: "The scanner stopped answering."
        case .unexpectedPacket(let type): "Unexpected packet type 0x\(String(type, radix: 16, uppercase: true))."
        case .didNotEnterCommandMode: "The scanner did not enter ESC/I-2 mode."
        case .maintenanceUnavailable: "FF-680W maintenance mode is unavailable for this connection or scanner."
        case .notReady(let status): "The scanner isn't ready: \(status)."
        case .settingsRejected(let fields): "The scanner rejected the settings: \(fields)."
        case .scanFailed(let fields): "Scan error: \(fields)."
        case .cancelledOnScanner: "The scan was cancelled on the scanner."
        case .noData(let duration): "No data from the scanner for \(duration)."
        case .emptyReply: "The scanner sent an empty reply."
        case .sessionBusy: "The scanner session is still opening or scanning; wait for it to finish (or stop the scan) first."
        case .unsupportedModel(let model):
            "This is \(model.map { "a \($0)" } ?? "an unknown scanner"), which this app doesn't accept. This package drives "
                + "Epson's ESC/I-2 scanners and has been tested with the FastFoto FF-680W only."
        case .fastFotoRequiresFF680W: "FastFoto colour requires a verified FF-680W session."
        case .noDocumentFeeder(let model):
            "The \(model ?? "scanner") has no document feeder. Scan from the glass instead."
        case .noGlass(let model):
            "The \(model ?? "scanner") has no glass to scan from. Load the document feeder instead."
        }
    }
}

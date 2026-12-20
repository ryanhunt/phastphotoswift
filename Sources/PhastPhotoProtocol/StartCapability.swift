/// Evidence for a foreground Start trigger, independent of scanning support.
/// A captured report does not establish that a particular phone, driver or network can receive it.
public enum StartCapability: Sendable, Equatable {
    case unverified
    case unavailable
    /// Try the FF-680W interrupt format. No matching report has been captured yet.
    case experimentalUSB
    /// Start seen on Windows, macOS and iPadOS over USB. Stop during a scan remains unconfirmed.
    case usbInterrupt
    /// NetScanMonitor v3 with the scanner's saved receiver name.
    case registeredWiFi
}

extension ScannerModel {
    public enum StartTransport: Sendable { case usb, wifi }

    public func startCapability(over transport: StartTransport) -> StartCapability {
        switch (self, transport) {
        case (.ff680w, .usb): .usbInterrupt
        case (.ff680w, .wifi): .registeredWiFi
        case (.ff640, .usb): .experimentalUSB
        case (.ff640, .wifi): .unavailable
        default: .unverified
        }
    }
}

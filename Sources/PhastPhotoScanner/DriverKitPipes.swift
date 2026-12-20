import PhastPhotoWiFi
#if os(macOS) || os(iOS)
import CPhastPhotoDriverKit
import PhastPhotoProtocol
import Foundation

/// ``USBPipes`` through the PhastPhoto USB driver extension (`Drivers/PhastPhotoUSBDriver`): each call goes to
/// the driver's user client, which does the bulk transfer on the scanner's interface. This is how USB works on
/// iPadOS, where apps can't open USB devices themselves.
///
/// IOKit calls block, so they run on a serial queue, off the cooperative pool. Builds on macOS too, so the
/// error mapping and "no driver" path are tested there; ``USBTransport`` uses it on iOS only.
///
/// A transfer timeout comes back as ``ScannerError/timedOut`` (on an iPad Pro M1, every 300 ms drain read on an
/// idle scanner timed out after 0.30-0.34 s); IOKit's and USB's timeout codes are both mapped, and which one the
/// driver returns wasn't logged. **Unverified on hardware:** how long the driver takes to come back after a reset.
final class DriverKitPipes: USBPipes, @unchecked Sendable {
    private let queue = DispatchQueue(label: "PhastPhotoScanner.DriverKitUSB")
    private let serverName: String?
    /// The per-transfer timeout sent to the driver; at least 1 (0 would mean no timeout).
    let timeoutMilliseconds: UInt32
    /// How long ``reclaim()`` waits for the driver to come back after a reset (it is torn down and matched again).
    private let reappearTimeout: TimeInterval
    // touched only on `queue`
    private var connection: ppusb_connection_t = 0

    private var selected: USBTransport.Attachment?

    struct ButtonIO: Sendable {
        var start: @Sendable (UInt32) throws -> Void = { connection in
            guard connection != 0 else { throw ScannerError.notConnected }
            try DriverKitPipes.check(ppusb_button_start(connection), during: "arm button")
        }
        var poll: @Sendable (UInt32) throws -> Data? = { connection in
            var bytes = [UInt8](repeating: 0, count: ScanButtonEvent.packetLength)
            var received = 0
            try DriverKitPipes.check(ppusb_button_poll(connection, &bytes, &received), during: "read button")
            guard received != 0 else { return nil }
            guard received == bytes.count else {
                throw ScannerError.connectionFailed("Invalid USB button report length.")
            }
            return Data(bytes)
        }
        var cancel: @Sendable (UInt32) -> Void = { _ = ppusb_button_cancel($0) }
    }

    private let buttons: ButtonIO

    init(serverName: String?, timeout: Duration, reappearTimeout: TimeInterval = 10, buttons: ButtonIO = .init()) {
        self.buttons = buttons
        self.serverName = serverName
        timeoutMilliseconds = Self.milliseconds(timeout)
        self.reappearTimeout = reappearTimeout
    }

    static func claim(serverName: String?, timeout: Duration,
                      attachment: USBTransport.Attachment? = nil) async throws -> DriverKitPipes {
        let pipes = DriverKitPipes(serverName: serverName, timeout: timeout)
        try Task.checkCancellation()
        do {
            try await pipes.onQueue {
                pipes.selected = attachment
                try pipes.openBlocking()
            }
        } catch is MissingService {
            throw Self.error(for: Status.notFound, during: "open")
        }
        if Task.isCancelled {
            await pipes.release()
            throw CancellationError()
        }
        return pipes
    }

    static func isDriverPresent(serverName: String?) -> Bool {
        withServerName(serverName) { ppusb_driver_present($0) }
    }

    /// A timeout in whole milliseconds, at least 1 (0 would mean no timeout).
    static func milliseconds(_ d: Duration) -> UInt32 {
        let ms = Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
        return max(1, UInt32(clamping: Int(ms.rounded(.up))))
    }

    func write(_ data: Data, timeout: Duration?) async throws {
        guard !data.isEmpty else { return }
        let ms = timeout.map(Self.milliseconds) ?? timeoutMilliseconds
        try await onQueue {
            let status = data.withUnsafeBytes { bytes in
                ppusb_write(self.connection, bytes.baseAddress, bytes.count, ms)
            }
            try Self.check(status, during: "write")
        }
    }

    func read(maxLength: Int, timeout: Duration?) async throws -> Data {
        let ms = timeout.map(Self.milliseconds) ?? timeoutMilliseconds
        return try await onQueue {
            var buffer = [UInt8](repeating: 0, count: maxLength)
            var received = 0
            let status = buffer.withUnsafeMutableBytes { bytes in
                ppusb_read(self.connection, bytes.baseAddress, bytes.count, ms, &received)
            }
            try Self.check(status, during: "read")
            return Data(buffer.prefix(received))
        }
    }

    /// Sends the reset and drops the connection: the driver instance is terminated with the device, whatever
    /// the call itself returns.
    // Only short user-client calls occupy the bulk queue. The dext owns the pending USB request.
    // A per-read token prevents late polling or cancellation from touching a reclaimed connection.
    private var activeButton: UUID?

    func readButton(onReady: @escaping @Sendable () -> Void) async throws -> Data {
        try Task.checkCancellation()
        let token = UUID()
        try await onQueue {
            guard self.activeButton == nil else {
                throw ScannerError.connectionFailed("A USB button read is already pending.")
            }
            try self.buttons.start(self.connection)
            self.activeButton = token
        }
        do {
            try Task.checkCancellation()
            onReady()
            while true {
                try await Task.sleep(for: .milliseconds(30))
                let packet: Data? = try await onQueue {
                    guard self.activeButton == token else { throw CancellationError() }
                    guard let report = try self.buttons.poll(self.connection) else { return nil }
                    self.activeButton = nil
                    return report
                }
                try Task.checkCancellation()
                if let packet { return packet }
            }
        } catch {
            try? await onQueue {
                if self.activeButton == token { self.cancelButtonBlocking() }
            }
            throw error
        }
    }

    private func cancelButtonBlocking() {
        guard activeButton != nil else { return }
        activeButton = nil
        buttons.cancel(connection)
    }

    func resetDevice() async throws {
        try await onQueue {
            guard self.connection != 0 else { throw ScannerError.notConnected }
            self.cancelButtonBlocking()
            _ = ppusb_reset(self.connection)
            self.closeBlocking()
        }
    }

    /// Opens a new connection, waiting for the driver to be matched again after a reset.
    func reclaim() async throws {
        let deadline = Date().addingTimeInterval(reappearTimeout)
        while true {
            try Task.checkCancellation()
            do {
                try await onQueue { try self.openBlocking() }
                if Task.isCancelled {
                    await release()
                    throw CancellationError()
                }
                return
            } catch is MissingService {
                guard Date() < deadline else { throw Self.error(for: Status.notFound, during: "open") }
                try await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    func release() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.closeBlocking()
                continuation.resume()
            }
        }
    }

    // MARK: private, on `queue`

    private struct MissingService: Error {}

    private func openBlocking() throws {
        closeBlocking()
        let devices = try USBTransport.driverServices(driverBundleID: serverName)
        guard !devices.isEmpty else { throw MissingService() }
        // Even an implicit single-device claim becomes pinned. A new registry entry
        // after reset requires fresh enumeration and selection by the caller.
        let target = try USBTransport.select(selected, from: devices)
        var opened: ppusb_connection_t = 0
        let status = ppusb_open_entry(serverName, target.id, &opened)
        if status == Status.notFound { throw MissingService() }
        try Self.check(status, during: "open")
        connection = opened
        selected = target
    }

    private func closeBlocking() {
        cancelButtonBlocking()
        ppusb_close(connection)
        connection = 0
    }

    private func onQueue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }

    private static func withServerName<T>(_ name: String?, _ body: (UnsafePointer<CChar>?) -> T) -> T {
        guard let name else { return body(nil) }
        return name.withCString { body($0) }
    }

    // MARK: errors

    /// IOKit statuses (`kern_return_t`), from the iOS SDK's `IOReturn.h` and `mach/message.h`.
    enum Status {
        static let timeout = Int32(bitPattern: 0xE000_02D6)  // kIOReturnTimeout
        static let usbTransactionTimeout = Int32(bitPattern: 0xE000_4051)  // kIOUSBTransactionTimeout
        static let notFound = Int32(bitPattern: 0xE000_02F0)  // kIOReturnNotFound (no driver service)
        static let notPermitted = Int32(bitPattern: 0xE000_02E2)  // kIOReturnNotPermitted
        static let notPrivileged = Int32(bitPattern: 0xE000_02C1)  // kIOReturnNotPrivileged
        static let exclusiveAccess = Int32(bitPattern: 0xE000_02C5)  // kIOReturnExclusiveAccess
        /// kIOReturnOverrun: the scanner sent more than the read asked for (seen on an iPad Pro after a scan
        /// was interrupted).
        static let overrun = Int32(bitPattern: 0xE000_02E8)
        /// kIOReturnBusy: the driver is still finishing a transfer an earlier connection started.
        static let busy = Int32(bitPattern: 0xE000_02D5)
        static let gone: Set<Int32> = [
            Int32(bitPattern: 0xE000_02C0),  // kIOReturnNoDevice
            Int32(bitPattern: 0xE000_02D9),  // kIOReturnNotAttached
            Int32(bitPattern: 0xE000_02D7),  // kIOReturnOffline
            // kIOReturnNotReady: the user client is going away (seen on an iPad Pro when the cable was pulled
            // mid-scan); our user client also returns it once it has no driver.
            Int32(bitPattern: 0xE000_02D8),
            Int32(bitPattern: 0xE000_02EB),  // kIOReturnAborted (the driver stopped mid-transfer)
            Int32(bitPattern: 0xE000_02ED),  // kIOReturnNotResponding
            0x1000_0003,  // MACH_SEND_INVALID_DEST: the connection died with the driver
            -308,  // MIG_SERVER_DIED
        ]
    }

    static let goneMessage = "The scanner was unplugged, or its USB driver stopped."
    static let notPermittedMessage = "This app isn't allowed to talk to the scanner's USB driver: it needs the "
        + "com.apple.developer.driverkit.communicates-with-drivers entitlement, signed by the driver's team."

    static func check(_ status: Int32, during operation: String? = nil) throws {
        if status == Status.overrun { throw USBStaleData() }
        if status != 0 { throw error(for: status, during: operation) }
    }

    /// `0xE00002EB`
    static func hex(_ status: Int32) -> String {
        "0x" + String(UInt32(bitPattern: status), radix: 16, uppercase: true)
    }

    /// The ``ScannerError`` for a failed call. With `operation` ("open", "write", "read"), a failure that isn't
    /// self-explanatory also names the call and the raw status, which is what tells the causes apart.
    static func error(for status: Int32, during operation: String? = nil) -> ScannerError {
        let detail = operation.map { " (USB \($0): \(hex(status)))" } ?? ""
        return switch status {
        case Status.timeout, Status.usbTransactionTimeout: .timedOut
        case Status.notFound: .connectionFailed(USBTransport.notPluggedInMessage)
        case Status.notPermitted, Status.notPrivileged: .connectionFailed(notPermittedMessage)
        case Status.exclusiveAccess, Status.busy: .connectionFailed(USBTransport.interfaceInUseMessage + detail)
        case _ where Status.gone.contains(status): .connectionFailed(goneMessage + detail)
        default: .connectionFailed("USB driver error \(hex(status))\(detail).")
        }
    }
}
#endif

#if os(macOS) || os(iOS)
import Foundation
import os
import PhastPhotoProtocol
#if os(macOS)
import IOKit
import IOUSBHost
#endif

/// What ``USBTransport`` needs from the USB stack: bulk writes and reads on the scanner's interface. On macOS
/// that is IOUSBHost (``IOUSBHostPipes``); on iPadOS it is the PhastPhoto USB driver extension
/// (``DriverKitPipes``). Tests supply a fake, because the real ones need the scanner.
protocol USBPipes: Sendable {
    /// One bulk OUT transfer of exactly `data` (endpoint `0x01`). Throws ``ScannerError/timedOut`` on timeout:
    /// `timeout`, or the pipes' own when `nil`.
    func write(_ data: Data, timeout: Duration?) async throws
    /// One bulk IN transfer asking for up to `maxLength` bytes (endpoint `0x82`). Throws
    /// ``ScannerError/timedOut`` on timeout (`timeout`, or the pipes' own when `nil`).
    func read(maxLength: Int, timeout: Duration?) async throws -> Data
    /// Reset the device (the same as replugging the cable). The interface must be re-claimed afterwards.
    ///
    /// Reads throw ``USBStaleData`` when the scanner sends more than was asked for (a USB overrun).
    func resetDevice() async throws
    /// Claim interface 0 again after ``resetDevice()``.
    func reclaim() async throws
    /// Release the interface.
    func release() async
    /// One interrupt IN transfer on endpoint `0x83` (the buttons): waits, with no timeout, until the scanner sends
    /// a packet. Runs beside bulk transfers. Cancelling the task, or ``release()``, ends the wait with an error.
    func readButton() async throws -> Data
}

extension USBPipes {
    /// Pipes that cannot read the buttons (the iPadOS driver has no selector for the interrupt endpoint yet).
    func readButton() async throws -> Data {
        throw ScannerError.connectionFailed(USBTransport.buttonUnsupportedMessage)
    }
}

/// The scanner sent more than a read asked for (a USB overrun): data left over from a session that ended
/// mid-scan, still queued in the scanner. Pipes throw it; ``USBTransport`` turns it into a reset or an error.
struct USBStaleData: Error {}

/// USB transport for the FF-680W: ESC/I-2 as raw bulk transfers, no "IS" framing and no lock.
///
/// Ports `_usb_device`, `_enter_usb`, `_xfer` and `command` (upstream ff680w.py:504-515, 567-630, commit a041a3f).
///
/// **macOS** talks to the device with IOUSBHost. Epson's driver and Epson Scan claim the interface too; while
/// one of them holds it, ``open()`` fails with ``interfaceInUseMessage``. A sandboxed Mac app needs the
/// `com.apple.security.device.usb` entitlement (Xcode: App Sandbox, Hardware, USB); without it the device can be
/// seen but not opened, which looks like "in use by another app".
///
/// **iPadOS** (M-series iPads, iPadOS 16 or later) has no USB API for apps: the app ships the PhastPhoto USB
/// driver extension (`Drivers/PhastPhotoUSBDriver`), the user enables it in Settings, and this transport talks
/// to it (``DriverKitPipes``). iPhones and iPads without an M-series chip can't load drivers: use Wi-Fi.
///
/// **Checked on hardware** (FF-680W, firmware 18.60): IOUSBHost from a Mac and the driver extension on an M1 iPad
/// Pro, for info, status and scans; on the Mac also a cancel and recovery after a session killed mid-page (29 Nov
/// 2026). The framing (``transfer(_:replyLength:)``) is unit tested with a fake.
public actor USBTransport: ScannerTransport {
    public static let vendorID = 0x04B8
    public static let productID = 0x016B
    public static let interfaceNumber = 0
    /// Bulk OUT endpoint address.
    public static let bulkOut: UInt8 = 0x01
    /// Bulk IN endpoint address.
    public static let bulkIn: UInt8 = 0x82
    /// Interrupt IN endpoint address: the buttons (``scanButtonEvents()``).
    public static let interruptIn: UInt8 = 0x83
    public static let buttonUnsupportedMessage = "The scanner's buttons can be read over USB on a Mac only."

    #if os(iOS)
    public static let notPluggedInMessage = "No scanner on USB: is the cable plugged all the way in (a case can stop "
        + "it), the scanner switched on, and the scanner driver enabled (Settings > General > Drivers)? USB needs an iPad with an M-series chip."
    #else
    public static let notPluggedInMessage = "No scanner on USB: is the cable plugged all the way in and the scanner switched on?"
    #endif
    public static let disconnectedMessage = "The scanner was unplugged from USB or switched off."
    public static let notAnsweringMessage = "The scanner isn't answering on USB. If a print is stuck, clear it; then "
        + "switch the scanner off and on and try again."
    public static let staleDataMessage = "The scanner sent more data than expected, probably left over from a scan "
        + "that was interrupted. Switch the scanner off and on, then try again."
    public static let interfaceInUseMessage =
        "The scanner's USB connection is in use by another app (Epson Scan?). Quit it and try again."
    public static let interfaceMissingMessage =
        "The scanner is on USB but its scanner interface isn't available yet: wait a few seconds, or unplug it and plug it in again."

    /// Over USB a poll costs about 3 ms; long naps add seconds per side.
    public nonisolated let pollInterval: Duration = .milliseconds(5)
    /// Longest wait for any one transfer.
    public nonisolated let timeout: Duration
    /// How long to wait after a device reset before claiming the interface again (upstream `time.sleep(2)`).
    nonisolated let settleDelay: Duration
    /// The first transfer's timeout: short, because a scanner left mid-scan doesn't take a write until its last
    /// reply is read, and waiting the full ``timeout`` for that only delays the recovery.
    nonisolated let firstTransferTimeout: Duration
    /// Each step of ending an interrupted scan (``endInterruptedScan(on:timeout:)``).
    nonisolated let recoveryTimeout: Duration
    /// The check for an interrupted scan on every ``open()`` (``interruptedScanRunning(on:timeout:)``): its first
    /// read waits this long when nothing is pending, which is the usual case.
    nonisolated let probeTimeout: Duration

    private let makePipes: @Sendable () async throws -> any USBPipes
    private var pipes: (any USBPipes)?
    /// True until the first transfer after ``open()``. A timeout or leftover data there means another session
    /// ended mid-scan: ``endInterruptedScan(on:timeout:)`` ends it, a reset as the last resort.
    private var awaitingFirstTransfer = false

    #if os(macOS)
    /// The scanner on USB (VID `0x04B8`, PID `0x016B`).
    public init(timeout: Duration = .seconds(60)) {
        self.init(timeout: timeout, settleDelay: .seconds(2)) { try await IOUSBHostPipes.claim(timeout: timeout) }
    }
    #else
    /// The scanner on USB through the PhastPhoto driver extension the app ships.
    /// - Parameter driverBundleID: the driver extension's bundle identifier, to match only the app's own driver;
    ///   `nil` matches any driver of the PhastPhoto class.
    public init(driverBundleID: String? = nil, timeout: Duration = .seconds(60)) {
        self.init(timeout: timeout, settleDelay: .seconds(2)) {
            try await DriverKitPipes.claim(serverName: driverBundleID, timeout: timeout)
        }
    }
    #endif

    init(timeout: Duration, settleDelay: Duration, firstTransferTimeout: Duration = .seconds(5),
         recoveryTimeout: Duration = .seconds(2), probeTimeout: Duration = .milliseconds(300),
         makePipes: @escaping @Sendable () async throws -> any USBPipes) {
        self.timeout = timeout
        self.settleDelay = settleDelay
        self.firstTransferTimeout = min(firstTransferTimeout, timeout)
        self.recoveryTimeout = min(recoveryTimeout, timeout)
        self.probeTimeout = min(probeTimeout, timeout)
        self.makePipes = makePipes
    }

    #if os(macOS)
    /// Whether a scanner is plugged in (without claiming it).
    public static func isScannerPresent() -> Bool {
        guard let service = IOUSBHostPipes.findService(IOUSBHostPipes.deviceMatching()) else { return false }
        IOObjectRelease(service)
        return true
    }
    #else
    /// Whether the driver extension is running for a plugged-in scanner (without claiming it). False also
    /// when the driver isn't enabled in Settings: the two can't be told apart.
    public static func isScannerPresent(driverBundleID: String? = nil) -> Bool {
        DriverKitPipes.isDriverPresent(serverName: driverBundleID)
    }
    #endif

    public func open() async throws {
        guard pipes == nil else { return }
        let opened = try await makePipes()
        pipes = ProcessInfo.processInfo.environment["PHASTPHOTO_USB_TRACE"] != nil ? TracingPipes(opened) : opened
        awaitingFirstTransfer = true
    }

    /// Each non-empty chunk is its own bulk transfer (a header and its parameter block sent together are never
    /// answered); empty chunks send nothing; then one read of up to `replyLength` bytes.
    public func transfer(_ chunks: [Data], replyLength: Int) async throws -> Data {
        guard let pipes else { throw ScannerError.notConnected }
        guard awaitingFirstTransfer else {
            do {
                return try await Self.exchange(chunks, replyLength: replyLength, on: pipes)
            } catch is USBStaleData {
                throw ScannerError.connectionFailed(Self.staleDataMessage)
            }
        }
        awaitingFirstTransfer = false
        // Before the first command: is another session's scan still running? Anything but scan commands (even
        // FS X, which is not one) wedges a scanner mid-scan, so that has to be found out with IMG and ended first.
        if (try? await Self.interruptedScanRunning(on: pipes, timeout: probeTimeout)) ?? true {
            try? await Self.endInterruptedScan(on: pipes, timeout: recoveryTimeout)
        }
        do {
            return try await Self.firstExchange(chunks, replyLength: replyLength, on: pipes, timeout: firstTransferTimeout)
        } catch where Self.leftMidCommand(error) {
            // A session that ended mid-scan (its app killed or crashed) leaves the scanner holding its last reply:
            // it takes no write until that is read, and the print in flight jams if nobody acts within about half
            // a minute. Read what it holds, let the page finish, end the scan with CAN and FIN, and retry. Seen on
            // the FF-680W (29 Nov 2026): that freed it with the print ejected, while a device reset mid-page
            // (upstream's `_enter_usb`, kept below as the last resort) jammed the print and left USB unanswered
            // until the scanner was switched off and on.
            if (try? await Self.endInterruptedScan(on: pipes, timeout: recoveryTimeout)) != nil,
               let reply = try? await Self.exchange(chunks, replyLength: replyLength, on: pipes) {
                return reply
            }
            try await reset()
            do {
                return try await Self.exchange(chunks, replyLength: replyLength, on: pipes)
            } catch is USBStaleData {
                throw ScannerError.connectionFailed(Self.staleDataMessage)
            } catch ScannerError.timedOut {
                throw ScannerError.connectionFailed(Self.notAnsweringMessage)
            }
        } catch is USBStaleData {
            throw ScannerError.connectionFailed(Self.staleDataMessage)
        }
    }

    /// A first-transfer failure that may be an interrupted session: no answer, or its leftovers.
    static func leftMidCommand(_ error: Error) -> Bool {
        if error is USBStaleData { return true }
        if case ScannerError.timedOut = error { return true }
        return false
    }

    /// As large as any one transfer the scanner sends (a 1 MiB `#BSZ` block; a header is a transfer of its own), so
    /// draining never overruns. No larger: the iPad driver refuses transfers over `PPUSB_MAX_TRANSFER` (1 MiB).
    static let drainLength = 1 << 20

    /// The first exchange after ``open()``: like ``exchange(_:replyLength:on:timeout:)``, but the read has room
    /// for anything. A reply longer than asked for is a dead session's, not ours: read whole it can be dropped,
    /// where a short read would overrun, lose it and stall the pipe (seen on the FF-680W).
    static func firstExchange(_ chunks: [Data], replyLength: Int, on pipes: any USBPipes,
                              timeout: Duration) async throws -> Data {
        for chunk in chunks where !chunk.isEmpty {
            try await pipes.write(chunk, timeout: timeout)
        }
        guard replyLength > 0 else { return Data() }
        let reply = try await pipes.read(maxLength: drainLength, timeout: timeout)
        guard reply.count <= replyLength else { throw USBStaleData() }
        return reply
    }

    /// Most `IMG ` polls spent letting an interrupted page finish.
    static let maxRecoveryPolls = 64

    /// Whether another session is still open on the scanner (a scan running, or command mode left without `FIN `),
    /// found without sending anything but `IMG `: something left to read, `IMG ` not taken, or any ESC/I-2 reply
    /// (`IMG ` mid-scan, `INVD` in command mode). Outside command mode the scanner answers `IMG ` with one byte;
    /// that byte is read and false returned. Seen on the FF-680W (29 Nov 2026): a scanner left idle mid-page
    /// answered `FS X` with `UNKN` and then took no more writes, while one sent only `IMG `, `CAN ` and `FIN `
    /// finished cleanly; in command mode `FS X` also gets `UNKN`.
    static func interruptedScanRunning(on pipes: any USBPipes, timeout: Duration) async throws -> Bool {
        if let leftover = try? await pipes.read(maxLength: drainLength, timeout: timeout), !leftover.isEmpty { return true }
        guard try await pollImage(on: pipes, timeout: timeout) != nil else {
            _ = try? await pipes.read(maxLength: drainLength, timeout: timeout)  // nothing more expected; be sure
            return false
        }
        return true
    }

    /// One `IMG ` poll, its body read too. `nil` when the answer is no ESC/I-2 header (a one-byte NAK outside
    /// command mode).
    static func pollImage(on pipes: any USBPipes, timeout: Duration) async throws -> ESCI2ReplyHeader? {
        try await pipes.write(ESCI2Command.image.requestHeader(parameterLength: 0), timeout: timeout)
        var reply = try await pipes.read(maxLength: drainLength, timeout: timeout)
        guard reply.count >= 64, let header = try? ESCI2ReplyHeader(reply.prefix(64)) else { return nil }
        while reply.count < 64 + header.bodyLength {  // the body, when it didn't come with the header
            let more = try await pipes.read(maxLength: drainLength, timeout: timeout)
            guard !more.isEmpty else { break }
            reply += more
        }
        return header
    }

    /// Ends a scan another session left running: reads whatever the scanner still holds (the rest of the reply
    /// that session never read), polls `IMG ` until nothing is in flight (the page ends and the next reply carries
    /// no `#typ`), then sends `CAN ` and `FIN `. The scanner took `CAN ` at that point; whether it does mid-page
    /// is untested. Throws if the scanner doesn't take them.
    static func endInterruptedScan(on pipes: any USBPipes, timeout: Duration) async throws {
        for _ in 0 ..< 64 {
            guard let leftover = try? await pipes.read(maxLength: drainLength, timeout: timeout), !leftover.isEmpty else { break }
        }
        for _ in 0 ..< maxRecoveryPolls {
            // not in a scan: no ESC/I-2 header or `INVD`
            guard let header = try await pollImage(on: pipes, timeout: timeout), !header.isInvalidCommand else { break }
            if !header.fields.contains("typ") { break }
        }
        for command in [ESCI2Command.cancel, .finish] {
            try await pipes.write(command.requestHeader(parameterLength: 0), timeout: timeout)
            _ = try await pipes.read(maxLength: drainLength, timeout: timeout)
        }
    }

    /// Reset the device, wait for it to come back (2 s) and claim the interface again.
    public func reset() async throws {
        guard let pipes else { throw ScannerError.notConnected }
        try await pipes.resetDevice()
        try await Task.sleep(for: settleDelay)
        try await pipes.reclaim()
    }

    /// The scanner's Start and Stop buttons, as they are pressed, until the stream's consumer stops or the transport
    /// closes (the stream then ends without an error). macOS only: on iPadOS the stream fails at once with
    /// ``buttonUnsupportedMessage``. ``open()`` first; nothing is sent to the scanner, and scans and queries on
    /// this transport go on beside it. The interface stays claimed while you listen, so Epson's own software
    /// cannot use the scanner on USB.
    ///
    /// **Not confirmed on hardware** (see ``ScanButtonEvent``; one run saw no packets): run `phastphoto --usb button`
    /// and press the buttons before relying on it. A press while the scanner sleeps may only wake it.
    public nonisolated func scanButtonEvents() -> AsyncThrowingStream<ScanButtonEvent, Error> {
        let packets = scanButtonPackets()
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await packet in packets { continuation.yield(ScanButtonEvent(packet: packet)) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// The raw packets behind ``scanButtonEvents()``, for checking what a scanner really sends.
    public nonisolated func scanButtonPackets() -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                guard let pipes = await self.pipes else { return continuation.finish(throwing: ScannerError.notConnected) }
                do {
                    while !Task.isCancelled { continuation.yield(try await pipes.readButton()) }
                    continuation.finish()
                } catch {
                    // a wait ended by the consumer stopping or by close() is the normal end, not a failure
                    let closed = await self.pipes == nil
                    continuation.finish(throwing: Task.isCancelled || closed ? nil : error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func close() async {
        guard let pipes else { return }
        self.pipes = nil
        awaitingFirstTransfer = false
        await pipes.release()
    }

    static func exchange(_ chunks: [Data], replyLength: Int, on pipes: any USBPipes,
                         timeout: Duration? = nil) async throws -> Data {
        for chunk in chunks where !chunk.isEmpty {
            try await pipes.write(chunk, timeout: timeout)
        }
        guard replyLength > 0 else { return Data() }
        let reply = try await pipes.read(maxLength: replyLength, timeout: timeout)
        return reply.count > replyLength ? reply.prefix(replyLength) : reply
    }
}

/// Logs every pipe call to standard error with its result and time, when `PHASTPHOTO_USB_TRACE` is set: for
/// diagnosing a scanner on the bench. ESC/I-2 headers are shown as text, other data by length.
final class TracingPipes: USBPipes {
    private let base: any USBPipes
    init(_ base: any USBPipes) { self.base = base }

    private func log<T>(_ what: String, _ body: () async throws -> T, describe: (T) -> String) async throws -> T {
        let clock = ContinuousClock(), start = clock.now
        do {
            let result = try await body()
            Self.emit("\(what) -> \(describe(result)) [\(clock.now - start)]")
            return result
        } catch {
            Self.emit("\(what) !! \(error) [\(clock.now - start)]")
            throw error
        }
    }

    private static func emit(_ line: String) {
        FileHandle.standardError.write(Data("usb: \(line)\n".utf8))
    }

    static func show(_ data: Data) -> String {
        if data.count >= 12, data[data.startIndex + 4] == UInt8(ascii: "x") {
            let text = String(decoding: data.prefix(64), as: UTF8.self).replacingOccurrences(of: "#---", with: "")
            return "\"\(text.filter { $0.isASCII && !$0.isNewline })\" (\(data.count) B)"
        }
        return data.count <= 4 ? data.map { String(format: "%02X", $0) }.joined(separator: " ") : "\(data.count) B"
    }

    func write(_ data: Data, timeout: Duration?) async throws {
        try await log("write \(Self.show(data)) t=\(timeout.map { "\($0)" } ?? "default")", { try await base.write(data, timeout: timeout) }) { "ok" }
    }
    func read(maxLength: Int, timeout: Duration?) async throws -> Data {
        try await log("read \(maxLength) t=\(timeout.map { "\($0)" } ?? "default")", { try await base.read(maxLength: maxLength, timeout: timeout) }) { Self.show($0) }
    }
    func resetDevice() async throws { try await log("reset", { try await base.resetDevice() }) { "ok" } }
    func reclaim() async throws { try await log("reclaim", { try await base.reclaim() }) { "ok" } }
    func release() async { await base.release() }
    func readButton() async throws -> Data {
        try await log("button", { try await base.readButton() }) { $0.map { String(format: "%02X", $0) }.joined(separator: " ") }
    }
}

// MARK: - IOUSBHost

#if os(macOS)
/// The real pipes: IOUSBHost on interface 0, blocking calls kept off the cooperative pool.
final class IOUSBHostPipes: USBPipes, @unchecked Sendable {
    private let queue = DispatchQueue(label: "PhastPhotoScanner.USB")
    private let timeoutSeconds: TimeInterval
    // touched only on `queue`
    private var interface: IOUSBHostInterface?
    private var outPipe: IOUSBHostPipe?
    private var inPipe: IOUSBHostPipe?
    private var buttonPipe: IOUSBHostPipe?

    private struct ButtonRequest: @unchecked Sendable {
        let pipe: IOUSBHostPipe
        let buffer: NSMutableData
    }

    private init(timeout: Duration) {
        timeoutSeconds = Self.seconds(timeout)
    }

    private static func seconds(_ d: Duration) -> TimeInterval {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    static func claim(timeout: Duration) async throws -> IOUSBHostPipes {
        let pipes = IOUSBHostPipes(timeout: timeout)
        try await pipes.reclaim()
        return pipes
    }

    static func deviceMatching() -> CFDictionary {
        matching("IOUSBHostDevice", interface: nil)
    }

    /// The scanner's only configuration.
    static let configurationValue = 1

    /// A matching dictionary for the scanner (`interface` nil) or one of its interfaces. USB matching only accepts
    /// whole key combinations: for an interface, vendor, product, interface number **and** configuration value.
    /// Without `bConfigurationValue` nothing matches (seen on macOS 27, 29 Nov 2026).
    static func matching(_ className: String, interface: Int?) -> CFDictionary {
        let dict = IOServiceMatching(className) as NSMutableDictionary
        dict["idVendor"] = USBTransport.vendorID
        dict["idProduct"] = USBTransport.productID
        if let interface {
            dict["bInterfaceNumber"] = interface
            dict["bConfigurationValue"] = configurationValue
        }
        return dict
    }

    /// The first registry entry matching `dictionary` (consumes it); the caller releases the result.
    static func findService(_ dictionary: CFDictionary) -> io_service_t? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, dictionary)
        return service == IO_OBJECT_NULL ? nil : service
    }

    func reclaim() async throws {
        try await onQueue { try self.claimBlocking() }
    }

    func write(_ data: Data, timeout: Duration?) async throws {
        let seconds = timeout.map(Self.seconds) ?? timeoutSeconds
        try await onQueue {
            guard let pipe = self.outPipe, let interface = self.interface else { throw ScannerError.notConnected }
            guard let buffer = try? interface.ioData(withCapacity: data.count) else {
                throw ScannerError.connectionFailed("Couldn't allocate a USB buffer.")
            }
            buffer.replaceBytes(in: NSRange(location: 0, length: data.count), withBytes: [UInt8](data))
            var sent = 0
            try Self.perform { try pipe.__sendIORequest(with: buffer, bytesTransferred: &sent, completionTimeout: seconds) }
        }
    }

    func read(maxLength: Int, timeout: Duration?) async throws -> Data {
        let seconds = timeout.map(Self.seconds) ?? timeoutSeconds
        return try await onQueue {
            guard let pipe = self.inPipe, let interface = self.interface else { throw ScannerError.notConnected }
            guard let buffer = try? interface.ioData(withCapacity: maxLength) else {
                throw ScannerError.connectionFailed("Couldn't allocate a USB buffer.")
            }
            var received = 0
            do {
                try Self.perform { try pipe.__sendIORequest(with: buffer, bytesTransferred: &received, completionTimeout: seconds) }
            } catch is USBStaleData {
                // an overrun leaves the pipe stalled, and every later read would fail at once: clear it
                try? pipe.clearStall()
                throw USBStaleData()
            }
            return Data(bytes: buffer.bytes, count: min(received, maxLength))
        }
    }

    func readButton() async throws -> Data {
        // More room than the 8 bytes expected: a read shorter than what arrives overruns and stalls the pipe.
        let capacity = 64
        let request = try await onQueue { () throws -> ButtonRequest in
            guard let interface = self.interface else { throw ScannerError.notConnected }
            if self.buttonPipe == nil {
                do {
                    self.buttonPipe = try interface.copyPipe(withAddress: Int(USBTransport.interruptIn))
                } catch {
                    throw ScannerError.connectionFailed("The scanner's button endpoint is missing: \(error.localizedDescription)")
                }
            }
            guard let pipe = self.buttonPipe, let buffer = try? interface.ioData(withCapacity: capacity) else {
                throw ScannerError.connectionFailed("Couldn't allocate a USB buffer.")
            }
            return ButtonRequest(pipe: pipe, buffer: buffer)
        }
        // An asynchronous request, not `sendIORequest`: a thread waiting in a synchronous interrupt read held up every
        // other call on the interface (buffers, bulk transfers, even the abort), and the process could not be killed
        // until the cable was pulled (macOS 27, 11 Dec 2026). Every IOUSBHost call stays on `queue`.
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                queue.async {
                    guard !cancelled.withLock({ $0 }) else { return continuation.resume(throwing: CancellationError()) }
                    do {
                        // IOUSBHost takes no completion timeout on an interrupt pipe: 0 waits until a packet or an abort.
                        try request.pipe.enqueueIORequest(with: request.buffer, completionTimeout: 0) { status, received in
                            guard status == kIOReturnSuccess else {
                                let error = NSError(domain: "IOUSBHost", code: Int(Int32(bitPattern: UInt32(truncatingIfNeeded: status))))
                                return continuation.resume(throwing: Self.mapped(error))
                            }
                            continuation.resume(returning: Data(bytes: request.buffer.bytes, count: min(received, capacity)))
                        }
                    } catch {
                        continuation.resume(throwing: Self.mapped(error))
                    }
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
            queue.async { try? request.pipe.__abort(with: .asynchronous) }
        }
    }

    func resetDevice() async throws {
        try await onQueue {
            self.releaseBlocking()
            guard let service = Self.findService(Self.deviceMatching()) else {
                throw ScannerError.connectionFailed(USBTransport.notPluggedInMessage)
            }
            defer { IOObjectRelease(service) }
            // a plain (not captured) device object is enough to send the port reset
            let device = try IOUSBHostDevice(__ioService: service, options: [], queue: nil, interestHandler: nil)
            defer { device.destroy() }
            try device.reset()
        }
    }

    func release() async {
        await onQueue { self.releaseBlocking() }
    }

    // MARK: private

    private func claimBlocking() throws {
        releaseBlocking()
        guard let device = Self.findService(Self.deviceMatching()) else {
            throw ScannerError.connectionFailed(USBTransport.notPluggedInMessage)
        }
        IOObjectRelease(device)
        guard let service = Self.findService(Self.matching("IOUSBHostInterface", interface: USBTransport.interfaceNumber)) else {
            // the device is there but its interface isn't published: not configured (yet), or still settling
            throw ScannerError.connectionFailed(USBTransport.interfaceMissingMessage)
        }
        defer { IOObjectRelease(service) }
        let interface: IOUSBHostInterface
        do {
            // exclusive ownership: fails while Epson's driver or Epson Scan holds the interface
            interface = try IOUSBHostInterface(__ioService: service, options: [], queue: nil, interestHandler: nil)
        } catch {
            throw ScannerError.connectionFailed("\(USBTransport.interfaceInUseMessage) (\(error.localizedDescription))")
        }
        do {
            outPipe = try interface.copyPipe(withAddress: Int(USBTransport.bulkOut))
            inPipe = try interface.copyPipe(withAddress: Int(USBTransport.bulkIn))
        } catch {
            interface.destroy()
            throw ScannerError.connectionFailed("The scanner's USB endpoints are missing: \(error.localizedDescription)")
        }
        self.interface = interface
    }

    private func releaseBlocking() {
        try? buttonPipe?.__abort(with: .asynchronous)  // ends a waiting button read
        buttonPipe = nil
        outPipe = nil
        inPipe = nil
        interface?.destroy()
        interface = nil
    }

    /// `kIOReturnTimeout` and `kIOUSBTransactionTimeout` (0xE0004051). The domain is not checked: it is
    /// unverified which one IOUSBHost reports.
    private static let timeoutCodes: Set<Int> = [
        Int(Int32(truncatingIfNeeded: kIOReturnTimeout)), Int(Int32(bitPattern: 0xE000_4051)),
    ]

    /// `kIOReturnOverrun`: the device sent more than the read asked for. IOUSBHost then stalls the pipe, and
    /// later transfers fail with `kUSBHostReturnPipeStalled` (0xE0005000) until it is cleared.
    private static let overrunCodes: Set<Int> = [
        Int(Int32(bitPattern: 0xE000_02E8)), Int(Int32(bitPattern: 0xE000_5000)),
    ]

    /// Maps IOUSBHost's timeout error to ``ScannerError/timedOut`` and an overrun to ``USBStaleData``.
    /// The scanner went away mid-transfer: `kIOReturnNoDevice`, `kIOReturnNotAttached`, `kIOReturnOffline`, and
    /// `kIOReturnAborted`, which is what pulling the cable mid-scan gave ("Unable to send IO.", 29 Nov 2026).
    private static let goneCodes: Set<Int> = [
        Int(Int32(bitPattern: 0xE000_02C0)), Int(Int32(bitPattern: 0xE000_02D9)),
        Int(Int32(bitPattern: 0xE000_02D7)), Int(Int32(bitPattern: 0xE000_02EB)),
    ]

    /// The library's error for an IOUSBHost error: a timeout, leftover data (an overrun or a stalled pipe), the
    /// scanner gone, or the error itself.
    static func mapped(_ error: Error) -> Error {
        let code = (error as NSError).code
        if timeoutCodes.contains(code) { return ScannerError.timedOut }
        if overrunCodes.contains(code) { return USBStaleData() }
        if goneCodes.contains(code) { return ScannerError.connectionFailed(USBTransport.disconnectedMessage) }
        return error
    }

    private static func perform(_ body: () throws -> Void) throws {
        do {
            try body()
        } catch {
            throw mapped(error)
        }
    }

    private func onQueue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }

    private func onQueue(_ work: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { continuation in
            queue.async {
                work()
                continuation.resume()
            }
        }
    }
}
#endif
#endif

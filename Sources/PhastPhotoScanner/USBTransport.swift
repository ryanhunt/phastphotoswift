import PhastPhotoWiFi
#if os(macOS) || os(iOS)
import Foundation
import os
import PhastPhotoProtocol
#if os(macOS)
import IOKit
import IOUSBHost
#endif

/// What ``USBTransport`` needs from the USB stack: bulk writes and reads on the scanner's interface. On macOS
/// that is IOUSBHost (``IOUSBHostPipes``) or, in the App Sandbox, IOUSBLib (``IOUSBLibPipes``); on iPadOS it is the
/// PhastPhoto USB driver extension (``DriverKitPipes``). Tests supply a fake, because the real ones need the scanner.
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
    func readButton(onReady: @escaping @Sendable () -> Void) async throws -> Data
}

extension USBPipes {
    /// Pipes that cannot read the buttons.
    func readButton(onReady: @escaping @Sendable () -> Void) async throws -> Data {
        throw ScannerError.connectionFailed(USBTransport.buttonUnsupportedMessage)
    }
}

/// The scanner sent more than a read asked for (a USB overrun): data left over from a session that ended
/// mid-scan, still queued in the scanner. Pipes throw it; ``USBTransport`` turns it into a reset or an error.
struct USBStaleData: Error {}

/// USB transport for Epson's ESC/I-2 scanners: raw bulk transfers, no "IS" framing and no lock.
///
/// It looks for the USB product IDs of every model in ``ScannerModel/all`` (``productIDs``), the FF-680W's first.
/// Only the FF-680W has been tried on USB. For the others the interface is picked by its class
/// (``scannerInterface(among:)``) and the endpoints are read from its descriptors, which is untested.
///
/// Ports `_usb_device`, `_enter_usb`, `_xfer` and `command` (upstream ff680w.py:504-515, 567-630, commit a041a3f).
///
/// **macOS** talks to the device with IOUSBHost, or with IOUSBLib in the App Sandbox, where macOS refuses IOUSBHost
/// (`Examples/SandboxProbe`). ``backend`` says which; it is chosen when the transport is made and never changes. A
/// sandboxed app needs the `com.apple.security.device.usb` entitlement. Epson's driver and Epson Scan claim the interface
/// too; while one of them holds it, ``open()`` fails with ``interfaceInUseMessage``.
///
/// **iPadOS** (M-series iPads, iPadOS 16 or later) has no USB API for apps: the app ships the PhastPhoto USB
/// driver extension (`Drivers/PhastPhotoUSBDriver`), the user enables it in Settings, and this transport talks
/// to it (``DriverKitPipes``). iPhones and iPads without an M-series chip can't load drivers: use Wi-Fi.
///
/// **Checked on hardware** (FF-680W, firmware 18.60): IOUSBHost from a Mac and the driver extension on an M1 iPad
/// Pro, for info, status and scans; on the Mac also a cancel and recovery after a session killed mid-page (29 Nov
/// 2026). The framing (``transfer(_:replyLength:)``) is unit tested with a fake.
public actor USBTransport: ScannerTransport {
    public static let vendorID = ScannerModel.epsonVendorID
    /// The FF-680W's product ID.
    public static let productID = ScannerModel.ff680w.usbProductID
    /// The product IDs looked for: every listed model's (``ScannerModel/usbProductIDs``), the FF-680W's first.
    public static let productIDs = ScannerModel.usbProductIDs
    /// The FF-680W's scanner interface, and the fallback when a device's interfaces can't be listed.
    public static let interfaceNumber = 0
    /// The FF-680W's bulk OUT endpoint address. Other models' are read from the interface's descriptors.
    public static let bulkOut: UInt8 = 0x01
    /// The FF-680W's bulk IN endpoint address.
    public static let bulkIn: UInt8 = 0x82
    /// The FF-680W's interrupt IN endpoint address: the buttons (``scanButtonEvents()``).
    public static let interruptIn: UInt8 = 0x83
    public static let buttonUnsupportedMessage = "No known Start reader for this USB attachment."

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
    public static let sandboxMessage =
        "macOS doesn't let this app use USB. A sandboxed app needs the com.apple.security.device.usb entitlement."
    public static let interfaceMissingMessage =
        "The scanner is on USB but its scanner interface isn't available yet: wait a few seconds, or unplug it and plug it in again."

    /// Over USB a poll costs about 3 ms; long naps add seconds per side.
    public nonisolated let pollInterval: Duration = .milliseconds(5)
    public nonisolated let maintenanceModeDelay: Duration? = .zero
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

    /// The macOS API a transport reaches the scanner with.
    public enum Backend: String, Sendable, Hashable, CaseIterable {
        /// IOUSBHost.framework. macOS refuses it in the App Sandbox.
        case ioUSBHost
        /// IOKit's older IOUSBLib plug-in. Works in the App Sandbox with `com.apple.security.device.usb`, and outside it.
        case ioUSBLib
    }

    /// The macOS API this transport uses; `nil` when it goes through the iPad driver extension.
    public nonisolated let backend: Backend?

    private let makePipes: @Sendable () async throws -> any USBPipes
    private var pipes: (any USBPipes)?
    // close() can run while the actor is suspended in an open or reset.
    private var generation: UInt64 = 0
    private var claiming = false
    /// True until the first transfer after ``open()``. A timeout or leftover data there means another session
    /// ended mid-scan: ``endInterruptedScan(on:timeout:)`` ends it, a reset as the last resort.
    private var awaitingFirstTransfer = false

    #if os(macOS)
    /// The first scanner on USB with a listed product ID (vendor `0x04B8`; the FF-680W's `0x016B` is tried first).
    /// Uses ``Backend/automatic``.
    public init(timeout: Duration = .seconds(60)) {
        self.init(timeout: timeout, backend: .automatic)
    }

    /// The same scanner through the macOS API you name. A failure is never retried through the other one.
    public init(timeout: Duration = .seconds(60), backend: Backend) {
        self.init(timeout: timeout, settleDelay: .seconds(2), backend: backend) {
            switch backend {
            case .ioUSBHost: try await IOUSBHostPipes.claim(timeout: timeout)
            case .ioUSBLib: try await IOUSBLibPipes.claim(timeout: timeout)
            }
        }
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

    /// Uses the exact driver service and bundle scope returned by attachedScanners.
    public init(attachment: Attachment, timeout: Duration = .seconds(60)) {
        self.init(timeout: timeout, settleDelay: .seconds(2)) {
            try await DriverKitPipes.claim(serverName: attachment.driverBundleID, timeout: timeout,
                                           attachment: attachment)
        }
    }

    init(timeout: Duration, settleDelay: Duration, firstTransferTimeout: Duration = .seconds(5),
         recoveryTimeout: Duration = .seconds(2), probeTimeout: Duration = .milliseconds(300), backend: Backend? = nil,
         makePipes: @escaping @Sendable () async throws -> any USBPipes) {
        self.timeout = timeout
        self.backend = backend
        self.settleDelay = settleDelay
        self.firstTransferTimeout = min(firstTransferTimeout, timeout)
        self.recoveryTimeout = min(recoveryTimeout, timeout)
        self.probeTimeout = min(probeTimeout, timeout)
        self.makePipes = makePipes
    }

    #if os(macOS)
    /// Whether a scanner is plugged in (without claiming it).
    public static func isScannerPresent() -> Bool {
        guard let device = IOUSBHostPipes.findDevice() else { return false }
        IOObjectRelease(device.service)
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
        try Task.checkCancellation()
        guard !claiming else { throw ScannerError.connectionFailed(Self.interfaceInUseMessage) }
        claiming = true
        defer { claiming = false }
        let attempt = generation
        let opened = try await makePipes()
        if Task.isCancelled || attempt != generation {
            await opened.release()
            throw CancellationError()
        }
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

    /// Reset the device and try to reclaim its interface. If DriverKit assigns a new entry ID,
    /// enumerate again and create a transport for the new attachment.
    public func reset() async throws {
        guard let pipes else { throw ScannerError.notConnected }
        guard !claiming else { throw ScannerError.connectionFailed(Self.interfaceInUseMessage) }
        try Task.checkCancellation()
        claiming = true
        defer { claiming = false }
        let attempt = generation
        // The reset owns the pipes until reclaim completes. Concurrent close invalidates
        // this attempt, and concurrent transfers cannot use a dead connection.
        self.pipes = nil
        do {
            try await pipes.resetDevice()
            try await Task.sleep(for: settleDelay)
            guard attempt == generation else { throw CancellationError() }
            try await pipes.reclaim()
            try Task.checkCancellation()
            guard attempt == generation else { throw CancellationError() }
            self.pipes = pipes
        } catch {
            awaitingFirstTransfer = false
            await pipes.release()
            throw error
        }
    }

    /// Decoded reports until the stream's consumer stops or the transport closes (then it ends without an error).
    /// ``open()`` first; nothing is sent to the scanner, and scans and queries on
    /// this transport go on beside it. The interface stays claimed while you listen, so Epson's own software
    /// cannot use the scanner on USB.
    ///
    /// The FF-680W Start report was verified on macOS with one- and two-sheet duplex scans.
    /// A press while the scanner sleeps may only wake it.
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

    /// Wait for one FF-680W Start report on an open USB transport without sending any scan commands.
    /// Use one button listener at a time. Cancelling this task ends the wait.
    public func waitForStart() async throws {
        try await waitForStart(onReady: {}, onEvent: { _ in })
    }

    private func waitForStart(onReady: @escaping @Sendable () -> Void,
                              onEvent: @Sendable (ScanButtonEvent) -> Void) async throws {
        guard let pipes else { throw ScannerError.notConnected }
        let attempt = generation
        var ready = onReady
        while true {
            try Task.checkCancellation()
            let packet = try await pipes.readButton(onReady: ready)
            ready = {}
            guard attempt == generation else { throw CancellationError() }
            try Task.checkCancellation()
            let event = ScanButtonEvent(packet: packet)
            onEvent(event)
            if event == .start { return }
        }
    }

    func withStart<T: Sendable>(onReady: @escaping @Sendable () -> Void, onEvent: @Sendable (ScanButtonEvent) -> Void,
                                _ batch: @Sendable (USBTransport) async throws -> T) async throws -> T {
        try await open()
        do {
            try await waitForStart(onReady: onReady, onEvent: onEvent)
            try Task.checkCancellation()
            let result = try await batch(self)
            await close()
            return result
        } catch {
            await close()
            throw error
        }
    }

    /// The raw packets behind ``scanButtonEvents()``, for checking what a scanner really sends.
    public nonisolated func scanButtonPackets() -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                guard let pipes = await self.pipes else { return continuation.finish(throwing: ScannerError.notConnected) }
                do {
                    while !Task.isCancelled { continuation.yield(try await pipes.readButton(onReady: {})) }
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
        generation &+= 1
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
    func readButton(onReady: @escaping @Sendable () -> Void) async throws -> Data {
        try await log("button", { try await base.readButton(onReady: onReady) }) { $0.map { String(format: "%02X", $0) }.joined(separator: " ") }
    }
}

// MARK: - Interface and endpoints

/// The endpoints of a scanner's interface: bulk OUT and IN for commands and images, and an interrupt IN for the
/// buttons when there is one.
struct USBEndpoints: Equatable, Sendable {
    var bulkOut: UInt8
    var bulkIn: UInt8
    var interruptIn: UInt8?

    init(bulkOut: UInt8, bulkIn: UInt8, interruptIn: UInt8?) {
        self.bulkOut = bulkOut
        self.bulkIn = bulkIn
        self.interruptIn = interruptIn
    }

    /// The FF-680W's, and the fallback when an interface's descriptors can't be read.
    static let ff680w = USBEndpoints(bulkOut: USBTransport.bulkOut, bulkIn: USBTransport.bulkIn, interruptIn: USBTransport.interruptIn)

    /// The first bulk OUT, bulk IN and interrupt IN among `endpoints` (`bEndpointAddress`, `bmAttributes`), in
    /// descriptor order; `nil` without both bulk endpoints.
    init?(choosingFrom endpoints: [(address: UInt8, attributes: UInt8)]) {
        func first(type: UInt8, input: Bool) -> UInt8? {
            endpoints.first { $0.attributes & 0x03 == type && ($0.address & 0x80 != 0) == input }?.address
        }
        guard let out = first(type: 2, input: false), let bulkIn = first(type: 2, input: true) else { return nil }
        self.init(bulkOut: out, bulkIn: bulkIn, interruptIn: first(type: 3, input: true))
    }
}

extension USBTransport {
    /// The interface to claim among a device's (number, `bInterfaceClass`): the first vendor-specific one (class
    /// `0xFF`), else interface 0, else the first. An all-in-one also has printer (and storage) interfaces of standard
    /// classes, so its scanner's is most likely the vendor-specific one; that is a guess, untested. The FF-680W's
    /// scanner interface is 0.
    static func scannerInterface(among interfaces: [(number: Int, interfaceClass: Int)]) -> Int? {
        let sorted = interfaces.sorted { $0.number < $1.number }
        return (sorted.first { $0.interfaceClass == 0xFF } ?? sorted.first { $0.number == 0 } ?? sorted.first)?.number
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
    private var endpoints = USBEndpoints.ff680w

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

    /// The first plugged-in scanner with a listed product ID (``USBTransport/productIDs``, the FF-680W's first),
    /// and that ID. The caller releases the service.
    static func findDevice() -> (service: io_service_t, productID: Int)? {
        for id in USBTransport.productIDs {
            if let service = findService(matching("IOUSBHostDevice", productID: id, interface: nil)) { return (service, id) }
        }
        return nil
    }

    /// The FF-680W's only configuration.
    static let configurationValue = 1

    /// A matching dictionary for a scanner (`interface` nil) or one of its interfaces. USB matching only accepts
    /// whole key combinations: for an interface, vendor, product, interface number **and** configuration value.
    /// Without `bConfigurationValue` nothing matches (seen on macOS 27, 29 Nov 2026).
    static func matching(_ className: String, productID: Int = USBTransport.productID, interface: Int?) -> CFDictionary {
        let dict = IOServiceMatching(className) as NSMutableDictionary
        dict["idVendor"] = USBTransport.vendorID
        dict["idProduct"] = productID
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

    func readButton(onReady: @escaping @Sendable () -> Void) async throws -> Data {
        let request = try await onQueue { () throws -> ButtonRequest in
            guard let interface = self.interface else { throw ScannerError.notConnected }
            if self.buttonPipe == nil {
                guard let address = self.endpoints.interruptIn else {
                    throw ScannerError.connectionFailed("The scanner has no button endpoint on USB.")
                }
                do {
                    self.buttonPipe = try interface.copyPipe(withAddress: Int(address))
                } catch {
                    throw ScannerError.connectionFailed("The scanner's button endpoint is missing: \(error.localizedDescription)")
                }
            }
            guard let pipe = self.buttonPipe else { throw ScannerError.notConnected }
            // Request one full packet. Start fills the FF-680W's 8-byte endpoint packet, so it cannot
            // terminate a longer read as a short packet (USB 3.2, 4.4.7.1).
            let packetSize = Int(UInt16(littleEndian: pipe.descriptors.pointee.descriptor.wMaxPacketSize) & 0x07ff)
            guard packetSize > 0, let buffer = try? interface.ioData(withCapacity: packetSize) else {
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
                            let count = min(received, request.buffer.length)
                            continuation.resume(returning: Data(bytes: request.buffer.bytes, count: count))
                        }
                        onReady()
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
            guard let found = Self.findDevice() else {
                throw ScannerError.connectionFailed(USBTransport.notPluggedInMessage)
            }
            defer { IOObjectRelease(found.service) }
            // a plain (not captured) device object is enough to send the port reset
            let device = try IOUSBHostDevice(__ioService: found.service, options: [], queue: nil, interestHandler: nil)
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
        guard let device = Self.findDevice() else {
            throw ScannerError.connectionFailed(USBTransport.notPluggedInMessage)
        }
        defer { IOObjectRelease(device.service) }
        let service = try Self.scannerInterface(of: device)
        defer { IOObjectRelease(service) }
        let interface: IOUSBHostInterface
        do {
            // exclusive ownership: fails while Epson's driver or Epson Scan holds the interface
            interface = try IOUSBHostInterface(__ioService: service, options: [], queue: nil, interestHandler: nil)
        } catch {
            throw ScannerError.connectionFailed("\(USBTransport.interfaceInUseMessage) (\(error.localizedDescription))")
        }
        let endpoints = USBEndpoints(choosingFrom: Self.endpointDescriptors(of: interface)) ?? .ff680w
        do {
            outPipe = try interface.copyPipe(withAddress: Int(endpoints.bulkOut))
            inPipe = try interface.copyPipe(withAddress: Int(endpoints.bulkIn))
        } catch {
            interface.destroy()
            throw ScannerError.connectionFailed("The scanner's USB endpoints are missing: \(error.localizedDescription)")
        }
        self.endpoints = endpoints
        self.interface = interface
    }

    /// The scanner interface of `device`: picked among its children in the registry
    /// (``USBTransport/scannerInterface(among:)``), or interface 0 by matching when none are listed there. The caller
    /// releases it.
    static func scannerInterface(of device: (service: io_service_t, productID: Int)) throws -> io_service_t {
        let candidates = interfaces(of: device.service)
        let number = USBTransport.scannerInterface(among: candidates.map { ($0.number, $0.interfaceClass) })
        var chosen: io_service_t?
        for candidate in candidates {
            if chosen == nil, candidate.number == number { chosen = candidate.service } else { IOObjectRelease(candidate.service) }
        }
        if let chosen { return chosen }
        guard let service = findService(matching("IOUSBHostInterface", productID: device.productID,
                                                  interface: USBTransport.interfaceNumber)) else {
            // the device is there but its interface isn't published: not configured (yet), or still settling
            throw ScannerError.connectionFailed(USBTransport.interfaceMissingMessage)
        }
        return service
    }

    /// The `IOUSBHostInterface` children of `device`, with their numbers and classes. The caller releases them.
    private static func interfaces(of device: io_service_t) -> [(service: io_service_t, number: Int, interfaceClass: Int)] {
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(device, kIOServicePlane, &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var found: [(service: io_service_t, number: Int, interfaceClass: Int)] = []
        var child = IOIteratorNext(iterator)
        while child != IO_OBJECT_NULL {
            if IOObjectConformsTo(child, "IOUSBHostInterface") != 0,
               let number = intProperty(child, "bInterfaceNumber"), let interfaceClass = intProperty(child, "bInterfaceClass") {
                found.append((child, number, interfaceClass))
            } else {
                IOObjectRelease(child)
            }
            child = IOIteratorNext(iterator)
        }
        return found
    }

    private static func intProperty(_ entry: io_registry_entry_t, _ key: String) -> Int? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int
    }

    /// `bEndpointAddress` and `bmAttributes` of each endpoint of `interface`, from its descriptors.
    static func endpointDescriptors(of interface: IOUSBHostInterface) -> [(address: UInt8, attributes: UInt8)] {
        let configuration = interface.configurationDescriptor
        let interfaceDescriptor = interface.interfaceDescriptor
        var found: [(address: UInt8, attributes: UInt8)] = []
        var current = UnsafeRawPointer(interfaceDescriptor).assumingMemoryBound(to: IOUSBDescriptorHeader.self)
        // an interface has at most 30 endpoints besides endpoint 0: the bound only guards against a bad descriptor
        while found.count < 32, let endpoint = IOUSBGetNextEndpointDescriptor(configuration, interfaceDescriptor, current) {
            found.append((endpoint.pointee.bEndpointAddress, endpoint.pointee.bmAttributes))
            current = UnsafeRawPointer(endpoint).assumingMemoryBound(to: IOUSBDescriptorHeader.self)
        }
        return found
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

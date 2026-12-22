#if os(macOS)
internal import CPhastPhotoIOUSBLib
import Foundation
import IOKit
import os
import PhastPhotoProtocol
import PhastPhotoWiFi
import Security

/// The calls ``IOUSBLibPipes`` makes on an open interface; tests supply a fake, because the real one needs the scanner.
/// All are made on the pipes' queue. Codes are `IOReturn`s.
protocol IOUSBLibInterface: AnyObject {
    /// The interrupt endpoint's packet size, 0 without one.
    var interruptPacketSize: Int { get }
    func write(_ data: Data, timeoutMs: UInt32) -> IOReturn
    func read(maxLength: Int, timeoutMs: UInt32) -> (code: IOReturn, data: Data)
    func clearInStall()
    /// Queues one interrupt read of a full packet. Unless this returns an error, `completion` runs once, on another
    /// thread: with the packet, or with `kIOReturnAborted` after ``abortInterrupt()``.
    func readInterrupt(completion: @escaping @Sendable (IOReturn, Data) -> Void) -> IOReturn
    func abortInterrupt()
    func close()
}

/// The pipes for sandboxed Mac apps: IOKit's IOUSBLib on the scanner's interface. macOS refuses IOUSBHost in the App
/// Sandbox, but allows this with `com.apple.security.device.usb`.
///
/// Built like ``IOUSBHostPipes``: blocking bulk transfers on a serial queue, and an asynchronous button read beside them.
final class IOUSBLibPipes: USBPipes, @unchecked Sendable {
    private let queue = DispatchQueue(label: "PhastPhotoScanner.IOUSBLib")
    private let timeout: Duration
    /// How long ``release()`` waits for an aborted button read to end.
    private let abortGrace: DispatchTimeInterval
    private let openInterface: @Sendable () throws -> any IOUSBLibInterface
    private let reenumerate: @Sendable () throws -> Void
    // touched only on `queue`
    private var interface: (any IOUSBLibInterface)?
    private var buttonWaits: [ButtonWait] = []

    init(timeout: Duration, abortGrace: DispatchTimeInterval = .seconds(2),
         openInterface: @escaping @Sendable () throws -> any IOUSBLibInterface = IOUSBLibPipes.openScanner,
         reenumerate: @escaping @Sendable () throws -> Void = IOUSBLibPipes.reenumerateScanner) {
        self.timeout = timeout
        self.abortGrace = abortGrace
        self.openInterface = openInterface
        self.reenumerate = reenumerate
    }

    deinit { interface?.close() }

    static func claim(timeout: Duration) async throws -> IOUSBLibPipes {
        let pipes = IOUSBLibPipes(timeout: timeout)
        try await pipes.reclaim()
        return pipes
    }

    func reclaim() async throws {
        try await onQueue {
            self.releaseBlocking()
            self.interface = try self.openInterface()
        }
    }

    func write(_ data: Data, timeout: Duration?) async throws {
        let limit = Self.milliseconds(timeout ?? self.timeout)
        try await onQueue {
            guard let interface = self.interface else { throw ScannerError.notConnected }
            try Self.check(interface.write(data, timeoutMs: limit), "WritePipeTO")
        }
    }

    func read(maxLength: Int, timeout: Duration?) async throws -> Data {
        let limit = Self.milliseconds(timeout ?? self.timeout)
        return try await onQueue {
            guard let interface = self.interface else { throw ScannerError.notConnected }
            let (code, data) = interface.read(maxLength: maxLength, timeoutMs: limit)
            do {
                try Self.check(code, "ReadPipeTO")
            } catch is USBStaleData {
                // an overrun leaves the pipe stalled, and every later read would fail at once: clear it
                interface.clearInStall()
                throw USBStaleData()
            }
            return data
        }
    }

    func readButton(onReady: @escaping @Sendable () -> Void) async throws -> Data {
        let wait = ButtonWait()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { self.arm(wait, continuation, onReady: onReady) }
            }
        } onCancel: {
            wait.cancel()
            // behind any bulk transfer that is running, as every call on the interface
            queue.async { if self.buttonWaits.contains(where: { $0 === wait }) { self.interface?.abortInterrupt() } }
        }
    }

    func resetDevice() async throws {
        try await onQueue {
            self.releaseBlocking()
            try self.reenumerate()
        }
    }

    func release() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.releaseBlocking()
                continuation.resume()
            }
        }
    }

    // MARK: On the queue

    private func arm(_ wait: ButtonWait, _ continuation: CheckedContinuation<Data, Error>, onReady: () -> Void) {
        guard wait.begin(continuation) else { return }
        guard let interface else { return wait.end(.failure(ScannerError.notConnected)) }
        guard interface.interruptPacketSize > 0 else {
            return wait.end(.failure(ScannerError.connectionFailed("The scanner has no button endpoint on USB.")))
        }
        buttonWaits.append(wait)
        let code = interface.readInterrupt { [weak self] code, packet in
            wait.end(Result { try Self.check(code, "ReadPipeAsync"); return packet })
            self?.queue.async { [weak self] in self?.buttonWaits.removeAll { $0 === wait } }
        }
        guard code == kIOReturnSuccess else {
            buttonWaits.removeAll { $0 === wait }
            return wait.end(Result { try Self.check(code, "ReadPipeAsync"); return Data() })
        }
        onReady()
    }

    /// Ends a waiting button read first: its callback must come before the interface goes.
    private func releaseBlocking() {
        guard let interface else { return }
        self.interface = nil
        if !buttonWaits.isEmpty {
            buttonWaits.forEach { $0.cancel() }
            interface.abortInterrupt()
            let deadline = DispatchTime.now() + abortGrace
            for wait in buttonWaits where !wait.waitForEnd(until: deadline) {
                wait.end(.failure(CancellationError()))  // never answered: don't leave the caller waiting
            }
            buttonWaits = []
        }
        interface.close()
    }

    private func onQueue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }

    // MARK: Values

    /// IOUSBLib takes 0 as "no timeout", so never less than 1.
    static func milliseconds(_ duration: Duration) -> UInt32 {
        let whole: Double = Double(duration.components.seconds) * 1000
        let fraction: Double = Double(duration.components.attoseconds) / 1e15
        let total: Double = whole + fraction
        if total < 1 { return 1 }
        return total >= Double(UInt32.max) ? .max : UInt32(total)
    }

    /// The library's error for an IOUSBLib code. IOUSBLib has its own code for a stall after an overrun
    /// (`kIOUSBPipeStalled`), and more ways to say that the scanner went away: `kIOReturnNotResponding`,
    /// `kIOReturnNotOpen` and `MACH_SEND_INVALID_DEST`. The rest are the codes IOUSBHost uses.
    static func check(_ code: IOReturn, _ call: String) throws {
        if code == kIOReturnSuccess { return }
        switch UInt32(bitPattern: code) {
        case 0xE000_404F: throw USBStaleData()
        case 0xE000_02ED, 0xE000_02CD, 0x1000_0003: throw ScannerError.connectionFailed(USBTransport.disconnectedMessage)
        default: break
        }
        throw IOUSBHostPipes.mapped(NSError(domain: "IOUSBLib", code: Int(code), userInfo: [
            NSLocalizedDescriptionKey: "\(call) failed with \(hex(code)).",
        ]))
    }

    static func hex(_ code: IOReturn) -> String { "0x" + String(UInt32(bitPattern: code), radix: 16, uppercase: true) }

    /// Why the interface didn't open. Only `kIOReturnExclusiveAccess` means that another program holds it (seen on the
    /// FF-680W, 23 Dec 2026); IOUSBHost can't tell that from the sandbox's refusal.
    static func openError(_ code: IOReturn, call: String, usbAllowed: Bool) -> ScannerError {
        if code == kIOReturnExclusiveAccess { return .connectionFailed(USBTransport.interfaceInUseMessage) }
        if !usbAllowed { return .connectionFailed(USBTransport.sandboxMessage) }
        return .connectionFailed("The scanner's USB interface didn't open: \(call) failed with \(hex(code)).")
    }

    // MARK: The scanner

    static func openScanner() throws -> any IOUSBLibInterface {
        guard let device = IOUSBHostPipes.findDevice() else {
            throw ScannerError.connectionFailed(USBTransport.notPluggedInMessage)
        }
        defer { IOObjectRelease(device.service) }
        let service = try IOUSBHostPipes.scannerInterface(of: device)
        defer { IOObjectRelease(service) }
        return try OpenIOUSBLibInterface(service: service)
    }

    /// The same as replugging the cable. Not checked on hardware.
    static func reenumerateScanner() throws {
        guard let device = IOUSBHostPipes.findDevice() else {
            throw ScannerError.connectionFailed(USBTransport.notPluggedInMessage)
        }
        defer { IOObjectRelease(device.service) }
        try check(ppiousblib_reenumerate(device.service), "USBDeviceReEnumerate")
    }
}

/// One caller waiting for a button packet. It gets exactly one result, whichever comes first.
private final class ButtonWait: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Data, Error>?
        var cancelled = false
    }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let ended = DispatchGroup()

    /// False, and the caller has its answer, if the wait was cancelled before it began.
    func begin(_ continuation: CheckedContinuation<Data, Error>) -> Bool {
        let cancelled = state.withLock {
            if !$0.cancelled { $0.continuation = continuation }
            return $0.cancelled
        }
        if cancelled { continuation.resume(throwing: CancellationError()) } else { ended.enter() }
        return !cancelled
    }

    /// From now on an aborted read is a cancellation, not an unplugged scanner.
    func cancel() { state.withLock { $0.cancelled = true } }

    func end(_ result: Result<Data, Error>) {
        let (continuation, cancelled) = state.withLock { state in
            let waiting = state.continuation
            state.continuation = nil
            return (waiting, state.cancelled)
        }
        guard let continuation else { return }
        if case .failure = result, cancelled { continuation.resume(throwing: CancellationError()) } else { continuation.resume(with: result) }
        ended.leave()
    }

    func waitForEnd(until deadline: DispatchTime) -> Bool { ended.wait(timeout: deadline) == .success }
}

// MARK: - The plug-in

/// The real interface.
private final class OpenIOUSBLibInterface: IOUSBLibInterface {
    private let usb: OpaquePointer
    /// Started by the first button read, so that a scan needs no thread of its own.
    private var events: RunLoopThread?

    init(service: io_service_t) throws {
        var opened: OpaquePointer?
        var step = PPIOUSBLIB_STEP_NONE
        let code = ppiousblib_open(service, &opened, &step)
        guard code == kIOReturnSuccess, let opened else {
            let call = switch step {
            case PPIOUSBLIB_STEP_PLUGIN: "IOCreatePlugInInterfaceForService"
            case PPIOUSBLIB_STEP_INTERFACE: "QueryInterface"
            case PPIOUSBLIB_STEP_OPEN: "USBInterfaceOpen"
            case PPIOUSBLIB_STEP_ENDPOINTS: "finding the endpoints"
            default: "allocating memory"
            }
            throw IOUSBLibPipes.openError(code, call: call, usbAllowed: USBTransport.Backend.sandboxAllowsUSB)
        }
        usb = opened
    }

    var interruptPacketSize: Int { Int(ppiousblib_interrupt_packet_size(usb)) }

    func write(_ data: Data, timeoutMs: UInt32) -> IOReturn {
        data.withUnsafeBytes { ppiousblib_write(usb, $0.baseAddress, UInt32($0.count), timeoutMs) }
    }

    func read(maxLength: Int, timeoutMs: UInt32) -> (code: IOReturn, data: Data) {
        var buffer = Data(count: maxLength)
        var received: UInt32 = 0
        let code = buffer.withUnsafeMutableBytes { ppiousblib_read(usb, $0.baseAddress, UInt32($0.count), timeoutMs, &received) }
        return (code, received == maxLength ? buffer : Data(buffer.prefix(Int(received))))
    }

    func clearInStall() { _ = ppiousblib_clear_in_stall(usb) }

    func readInterrupt(completion: @escaping @Sendable (IOReturn, Data) -> Void) -> IOReturn {
        if events == nil {
            var source: Unmanaged<CFRunLoopSource>?
            let code = ppiousblib_create_event_source(usb, &source)
            guard code == kIOReturnSuccess, let source = source?.takeRetainedValue() else {
                return code == kIOReturnSuccess ? kIOReturnError : code
            }
            events = RunLoopThread(source: source)
        }
        // The callback owns the read. If it never comes the read is leaked, because the system may still write to it.
        let read = Unmanaged.passRetained(InterruptRead(size: interruptPacketSize, completion: completion))
        let buffer = read.takeUnretainedValue().buffer
        let code = ppiousblib_read_interrupt(usb, buffer.baseAddress, UInt32(buffer.count), { context, code, count in
            guard let context else { return }
            Unmanaged<InterruptRead>.fromOpaque(context).takeRetainedValue().finish(code, count: Int(bitPattern: count))
        }, read.toOpaque())
        if code != kIOReturnSuccess { read.release() }
        return code
    }

    func abortInterrupt() { _ = ppiousblib_abort_interrupt(usb) }

    func close() {
        events?.stop()
        events = nil
        ppiousblib_close(usb)
    }
}

private final class InterruptRead {
    let buffer: UnsafeMutableRawBufferPointer
    private let completion: @Sendable (IOReturn, Data) -> Void

    init(size: Int, completion: @escaping @Sendable (IOReturn, Data) -> Void) {
        buffer = .allocate(byteCount: size, alignment: 8)
        self.completion = completion
    }

    deinit { buffer.deallocate() }

    func finish(_ code: IOReturn, count: Int) {
        completion(code, code == kIOReturnSuccess ? Data(buffer.prefix(max(0, count))) : Data())
    }
}

/// A thread that runs a run loop for one source. IOUSBLib delivers completions only through a run loop, and the app's main
/// one may be busy or not running.
final class RunLoopThread: @unchecked Sendable {
    private let source: CFRunLoopSource
    private var loop: CFRunLoop?  // set before init returns, then only read
    private let running = DispatchGroup()

    init(source: CFRunLoopSource) {
        self.source = source
        let started = DispatchSemaphore(value: 0)
        running.enter()
        let thread = Thread { [self] in
            loop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(loop, self.source, .defaultMode)
            started.signal()
            CFRunLoopRun()
            running.leave()
        }
        thread.name = "PhastPhotoScanner.IOUSBLib.events"
        thread.start()
        started.wait()
    }

    var isFinished: Bool { running.wait(timeout: .now()) == .success }

    func wakeUp() { CFRunLoopWakeUp(loop) }

    /// Returns when the thread has left IOUSBLib's delivery code, so that the interface can be freed.
    func stop() {
        if isFinished { return }
        // queued on the loop, because stopping a loop that hasn't begun to run does nothing
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { [self] in
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .defaultMode)
            CFRunLoopStop(CFRunLoopGetCurrent())
        }
        wakeUp()
        // on its own thread (the last reference went in a completion) it can't wait for itself
        if CFRunLoopGetCurrent() !== loop { _ = running.wait(timeout: .now() + 2) }
    }
}

// MARK: - Which API

extension USBTransport.Backend {
    /// IOUSBLib in the App Sandbox, where macOS refuses IOUSBHost; IOUSBHost everywhere else.
    static func preferred(sandboxed: Bool) -> Self { sandboxed ? .ioUSBLib : .ioUSBHost }

    /// The backend `USBTransport()` uses in this process.
    public static var automatic: Self { preferred(sandboxed: hasEntitlement("com.apple.security.app-sandbox")) }

    /// False in a sandboxed app that lacks the USB entitlement.
    static var sandboxAllowsUSB: Bool {
        !hasEntitlement("com.apple.security.app-sandbox") || hasEntitlement("com.apple.security.device.usb")
    }

    private static func hasEntitlement(_ name: String) -> Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return SecTaskCopyValueForEntitlement(task, name as CFString, nil) as? Bool ?? false
    }
}
#endif

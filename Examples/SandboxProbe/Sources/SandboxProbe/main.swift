// Which USB operations work for the same app with and without App Sandbox? See README.md.
// Without --device or --iousblib it doesn't touch USB at all.

import Foundation
import IOKit
import IOUSBHost
import PhastPhotoProtocol
import PhastPhotoScanner
import PhastPhotoTesting
import Security

let usage = """
    SandboxProbe                       show the sandbox state and the steps; no USB
    SandboxProbe --simulate            run the steps on a simulated scanner; no USB
    SandboxProbe --device [--scan] [--start]
                                       run them on the FF-680W. --scan feeds the paper that is loaded (duplex, nothing
                                       is saved); --start waits a minute for the Start button
    SandboxProbe --device --hold SECONDS
                                       claim the USB interface and keep it, sending nothing, while the other variant runs
    SandboxProbe --iousblib            the same scanner through IOUSBLib: open, INFO, status, a cancelled Start read,
                                       release and a fresh open. Feeds no paper
    """

/// An error without anything that identifies the scanner: the domain and code of a system error, a package error's text.
func clean(_ error: any Error, hiding serial: String? = nil) -> String {
    let text = switch error {
    case is CancellationError: "cancelled"
    case let error as ProbeError: error.description
    case let error as ScannerError: error.errorDescription ?? "scanner error"
    default: "\((error as NSError).domain) 0x\(String(UInt32(truncatingIfNeeded: (error as NSError).code), radix: 16))"
    }
    return hide(serial, in: text)
}

func hide(_ serial: String?, in text: String) -> String {
    guard let serial, !serial.isEmpty else { return text }
    return text.replacingOccurrences(of: serial, with: "<serial>")
}

func entitlement(_ name: String) -> Bool {
    guard let task = SecTaskCreateFromSelf(nil) else { return false }
    return SecTaskCopyValueForEntitlement(task, name as CFString, nil) as? Bool ?? false
}

/// Each step's result, as a row of the README's table.
actor Report {
    private(set) var failed = false

    @discardableResult
    func step(_ name: String, hiding serial: String? = nil, _ body: @Sendable () async throws -> String) async -> Bool {
        do {
            print("| \(name) | ok: \(hide(serial, in: try await body())) |")
            return true
        } catch {
            failed = true
            print("| \(name) | failed: \(clean(error, hiding: serial)) |")
            return false
        }
    }
}

/// The scanner interfaces IOKit lists. The caller releases them.
func interfaces() -> [io_service_t] {
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostInterface"), &iterator) == KERN_SUCCESS else { return [] }
    defer { IOObjectRelease(iterator) }
    func number(_ service: io_service_t, _ key: String) -> Int? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int
    }
    var found: [io_service_t] = []
    while case let service = IOIteratorNext(iterator), service != 0 {
        if number(service, "idVendor") == Int(USBTransport.vendorID), number(service, "idProduct") == Int(USBTransport.productID),
           number(service, "bInterfaceNumber") == USBTransport.interfaceNumber {
            found.append(service)
        } else {
            IOObjectRelease(service)
        }
    }
    return found
}

func enumerate(_ report: Report) async -> Bool {
    await report.step("Enumerate") {
        let services = interfaces()
        services.forEach { IOObjectRelease($0) }
        guard !services.isEmpty else { throw ScannerError.connectionFailed(USBTransport.notPluggedInMessage) }
        return "\(services.count) scanner interface\(services.count == 1 ? "" : "s")"
    }
}

/// IOUSBHost itself, for the system's own error code: ``USBTransport`` reports a refusal as "in use by another app". In the
/// sandbox a refusal is the expected answer, and the reason ``USBTransport`` uses IOUSBLib there.
func rawIOUSBHost(_ report: Report) async {
    _ = await enumerate(report)
    await report.step("IOUSBHost: claim and release the interface") {
        let services = interfaces()
        defer { services.forEach { IOObjectRelease($0) } }
        guard let service = services.first else { throw ScannerError.connectionFailed(USBTransport.notPluggedInMessage) }
        do {
            let interface = try IOUSBHostInterface(__ioService: service, options: [], queue: nil, interestHandler: nil)
            interface.destroy()
            return "claimed"
        } catch where USBTransport.Backend.automatic == .ioUSBLib {
            return "refused, as expected here: \(clean(error))"
        }
    }
}

/// Session open with `INFO`, status, a duplex scan and release, then a fresh open to show that the release worked.
func runSession(_ report: Report, scan: Bool, makeTransport: @escaping @Sendable () -> any ScannerTransport) async {
    let session = ScannerSession(transport: makeTransport(), requiredModel: .exactly(ScannerModel.ff680w.name))
    guard await report.step("Open, command mode, INFO", {
        try await session.open()
        let info = try await session.info()
        return "\(info.productName ?? "?"), firmware \(info.firmwareVersion ?? "?")"
    }) else { return await session.close() }
    let serial = try? await session.info().serialNumber
    await report.step("Status", hiding: serial) { "\(try await session.status())" }
    if scan {
        await report.step("Duplex scan, 300 dpi", hiding: serial) {
            let bytes = Counter()
            let summary = try await session.scan(ScanSettings(resolution: 300, duplex: true)) { await bytes.add($0.jpeg.count) }
            return "\(summary.pageCount) sides, \(await bytes.total / 1024) KB, discarded"
        }
    }
    await session.close()
    await report.step("Release, then a fresh open", hiding: serial) {
        let next = ScannerSession(transport: makeTransport(), requiredModel: .exactly(ScannerModel.ff680w.name))
        try await next.open()
        await next.close()
        return "opened and released"
    }
}

/// Commands beside a waiting Start read, then a release with the read still pending. No paper and no press.
func runBesideStart(_ report: Report) async {
    await report.step("INFO and status while a Start read waits") {
        let transport = USBTransport()
        try await transport.open()
        let ended = Counter()
        let listener = Task {
            defer { Task { await ended.add(1) } }
            try await transport.waitForStart()
        }
        try? await Task.sleep(for: .milliseconds(500))
        let session = ScannerSession(transport: transport, requiredModel: .exactly(ScannerModel.ff680w.name))
        do {
            try await session.open()
            _ = try await session.info()
            _ = try await session.status()
            guard await ended.total == 0 else { throw ProbeError.interrupt("the Start read ended by itself") }
        } catch {
            listener.cancel()
            await session.close()
            throw error
        }
        await session.close()
        _ = await listener.result
        return "answered, and the release ended the read"
    }
}

actor Counter {
    private(set) var total = 0
    func add(_ count: Int) { total += count }
}

/// Start arrives on the interrupt endpoint. No press within a minute also shows that a pending read can be cancelled.
func waitForStart(_ report: Report) async {
    await report.step("Start after a fresh open") {
        let transport = USBTransport()
        try await transport.open()
        print("press Start within a minute...")
        let result = await withTaskGroup(of: Result<Bool, any Error>.self) { group in
            group.addTask { await Result { try await transport.waitForStart(); return true } }
            group.addTask { await Result { try await Task.sleep(for: .seconds(60)); return false } }
            let first = await group.next()!
            group.cancelAll()
            return first
        }
        await transport.close()
        return try result.get() ? "received" : "not pressed; the wait was cancelled and the interface released"
    }
}

extension Result where Failure == any Error {
    init(_ body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}

func run(_ mode: Mode) async -> Int32 {
    let sandboxed = entitlement("com.apple.security.app-sandbox")
    let system = ProcessInfo.processInfo.operatingSystemVersionString
    print("\(sandboxed ? "sandboxed" : "not sandboxed"), device.usb entitlement: \(entitlement("com.apple.security.device.usb") ? "yes" : "no"), "
        + "in a container: \(ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] == nil ? "no" : "yes"), macOS \(system)")
    print("USBTransport uses \(USBTransport.Backend.automatic.rawValue) here")
    let report = Report()
    switch mode {
    case .explain:
        print(usage)
    case .simulate:
        let scanner = SimulatedScanner()
        let side = fakeScanJPEG()
        await scanner.load(prints: [SimulatedPrint(picture: side, back: side)])
        await runSession(report, scan: true) { SimulatedTransport(scanner: scanner) }
    case .hold(let seconds):
        await report.step("Hold the interface for \(seconds) s") {
            let transport = USBTransport()
            try await transport.open()
            print("holding; run the other variant now")
            try? await Task.sleep(for: .seconds(seconds))
            await transport.close()
            return "held and released"
        }
    case .iousblib:
        await runIOUSBLib(report)
    case .device(let scan, let start):
        await rawIOUSBHost(report)
        await runSession(report, scan: scan) { USBTransport() }
        if !Task.isCancelled { await runBesideStart(report) }
        if start, !Task.isCancelled { await waitForStart(report) }
    }
    return await report.failed ? 1 : 0
}

setvbuf(stdout, nil, _IOLBF, 0)
guard let mode = Mode(Array(CommandLine.arguments.dropFirst())) else {
    print(usage)
    exit(64)
}
let task = Task { await run(mode) }
// Dying during a scan leaves the scanner stuck: Ctrl-C cancels the scan and releases it instead.
signal(SIGINT, SIG_IGN)
let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
interrupt.setEventHandler { task.cancel() }
interrupt.resume()
exit(await task.value)

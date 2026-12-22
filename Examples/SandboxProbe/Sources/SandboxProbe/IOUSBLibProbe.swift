import CIOUSBLib
import Foundation
import IOKit
import PhastPhotoProtocol
import PhastPhotoScanner

/// Interface 0 through IOUSBLib. Unchecked: the probe's steps use it one at a time.
final class IOUSBLibPipes: BulkPipes, @unchecked Sendable {
    private var usb: OpaquePointer?
    let endpoints: probe_usb_endpoints

    convenience init() throws {
        let services = interfaces()
        defer { services.forEach { IOObjectRelease($0) } }
        guard let service = services.first else { throw ScannerError.connectionFailed(USBTransport.notPluggedInMessage) }
        try self.init(service: service)
    }

    init(service: io_service_t) throws {
        var opened: OpaquePointer?
        var step = PROBE_USB_STEP_NONE
        let code = probe_usb_open(service, &opened, &step)
        guard code == kIOReturnSuccess, let opened else {
            let call = switch step {
            case PROBE_USB_STEP_PLUGIN: "IOCreatePlugInInterfaceForService"
            case PROBE_USB_STEP_INTERFACE: "QueryInterface"
            case PROBE_USB_STEP_OPEN: "USBInterfaceOpen"
            case PROBE_USB_STEP_ENDPOINTS: "finding the bulk endpoints"
            default: "allocating memory"
            }
            throw ProbeError.system(call: call, code: code)
        }
        usb = opened
        endpoints = probe_usb_get_endpoints(opened)
    }

    deinit { try? close() }

    func write(_ data: Data, timeout: UInt32) throws {
        let usb = try opened()
        let code = data.withUnsafeBytes { probe_usb_write(usb, $0.baseAddress, UInt32($0.count), timeout) }
        try Self.check(code, "WritePipeTO")
    }

    func read(maxLength: Int, timeout: UInt32) throws -> Data {
        let usb = try opened()
        var buffer = [UInt8](repeating: 0, count: maxLength)
        var received: UInt32 = 0
        let code = buffer.withUnsafeMutableBytes { probe_usb_read(usb, $0.baseAddress, UInt32($0.count), timeout, &received) }
        // An overrun or a stall: every later read would fail at once. Not after a timeout, where nothing was moved.
        if Self.stalled.contains(UInt32(bitPattern: code)) { _ = probe_usb_clear_in_stall(usb) }
        try Self.check(code, "ReadPipeTO")
        return Data(buffer.prefix(Int(received)))
    }

    /// Arms a read on the Start endpoint, cancels it after two seconds and expects its callback to say "aborted".
    func armAndCancelStart() throws -> String {
        let usb = try opened()
        guard endpoints.interruptIn != 0 else { throw ProbeError.interrupt("the interface has no interrupt endpoint") }
        return try Self.describe(probe_usb_arm_and_cancel(usb, 2000, 2000), packetSize: Int(endpoints.interruptPacketSize))
    }

    static func describe(_ result: probe_usb_interrupt, packetSize: Int) throws -> String {
        try check(result.armed, "arming with ReadPipeAsync")
        if result.endedEarly {
            guard result.completion == kIOReturnSuccess else {
                throw ProbeError.system(call: "the read ended by itself:", code: result.completion)
            }
            throw ProbeError.interrupt("a report came before the cancel (Start pressed?): run it again without pressing")
        }
        try check(result.aborted, "AbortPipe")
        guard result.completed else { throw ProbeError.interrupt("cancelled, but the read's callback never came") }
        guard result.completion == kIOReturnAborted else {
            throw ProbeError.system(call: "cancelled, but the read ended with", code: result.completion)
        }
        return "\(packetSize)-byte read armed, cancelled after 2 s, ended with \"aborted\""
    }

    /// Safe to call twice.
    func close() throws {
        guard let usb else { return }
        self.usb = nil
        try Self.check(probe_usb_close(usb), "USBInterfaceClose")
    }

    private func opened() throws -> OpaquePointer {
        guard let usb else { throw ScannerError.notConnected }
        return usb
    }

    /// `kIOReturnTimeout`, `kIOUSBTransactionTimeout`.
    private static let timeouts: Set<UInt32> = [0xE000_02D6, 0xE000_4051]
    /// `kIOReturnOverrun`, `kIOUSBPipeStalled`, `kUSBHostReturnPipeStalled`.
    private static let stalled: Set<UInt32> = [0xE000_02E8, 0xE000_404F, 0xE000_5000]

    private static func check(_ code: Int32, _ call: String) throws {
        if code == kIOReturnSuccess { return }
        throw timeouts.contains(UInt32(bitPattern: code)) ? ProbeError.timedOut : ProbeError.system(call: call, code: code)
    }
}

/// Open, `FS X`, `INFO`, status, a cancelled Start read, release and a fresh open. Feeds no paper. Once command mode is
/// tried, `FIN ` is always sent, and the interface is always released, also after a failure or Ctrl-C.
func runIOUSBLib(_ report: Report) async {
    guard await enumerate(report) else { return }
    let opened = Box<IOUSBLibPipes>()
    guard await report.step("IOUSBLib: open interface 0", {
        let pipes = try IOUSBLibPipes()
        opened.value = pipes
        let e = pipes.endpoints
        let addresses = [e.bulkOut, e.bulkIn, e.interruptIn].map { "0x" + String($0, radix: 16) }
        return "endpoints " + addresses.joined(separator: ", ")
    }), let pipes = opened.value else { return }

    let bulkWorked = await runBulk(report, pipes)
    await report.step("Arm a Start read and cancel it") {
        try Task.checkCancellation()
        return try pipes.armAndCancelStart()
    }
    guard await report.step("Release", {
        try pipes.close()
        return "closed"
    }) else { return }
    await report.step("Open again") {
        try Task.checkCancellation()
        let again = try IOUSBLibPipes()
        defer { try? again.close() }
        guard bulkWorked else { return "opened and released, nothing sent" }
        let scanner = BulkScanner(pipes: again)
        _ = try scanner.endInterruptedScan()
        let entered = Result { try scanner.enterCommandMode() }
        let left = Result { try scanner.command(.finish) }
        try entered.get()
        _ = try left.get()
        try again.close()
        return "command mode entered and left, released"
    }
}

/// Whether every bulk step worked. If a scan from another session can't be ended, nothing else is sent.
private func runBulk(_ report: Report, _ pipes: IOUSBLibPipes) async -> Bool {
    let scanner = SendableScanner(pipes)
    guard await report.step("No scan left running", {
        try Task.checkCancellation()
        return try scanner.bulk.endInterruptedScan() ? "another session's scan was ended with CAN and FIN" : "none"
    }) else { return false }
    guard !Task.isCancelled else { return false }
    let serial = Box<String>()
    var worked = await report.step("Command mode (FS X)") {
        try scanner.bulk.enterCommandMode()
        return "acknowledged"
    }
    if worked {
        worked = await report.step("INFO") {
            let info = ScannerInfo(fields: ESCI2Fields(parsing: try scanner.bulk.command(.info).body))
            serial.value = info.serialNumber
            guard info.productName == ScannerModel.ff680w.name else { throw ScannerError.unsupportedModel(info.productName) }
            return "\(ScannerModel.ff680w.name), firmware \(info.firmwareVersion ?? "?")"
        }
    }
    if worked {
        worked = await report.step("Status", hiding: serial.value) {
            let reply = try scanner.bulk.command(.status)
            return "\(ScannerStatus(fields: ESCI2Fields(parsing: reply.body), headerFields: reply.header.fields))"
        }
    }
    let left = await report.step("Leave command mode (FIN)") {
        _ = try scanner.bulk.command(.finish)
        return "acknowledged"
    }
    return worked && left
}

/// Carries a value out of a step. Unchecked: the steps run one after another.
private final class Box<Value>: @unchecked Sendable { var value: Value? }

private struct SendableScanner: @unchecked Sendable {
    let bulk: BulkScanner
    init(_ pipes: IOUSBLibPipes) { bulk = BulkScanner(pipes: pipes) }
}

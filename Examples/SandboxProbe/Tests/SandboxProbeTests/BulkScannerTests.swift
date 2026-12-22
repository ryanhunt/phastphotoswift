import CIOUSBLib
import Foundation
import PhastPhotoProtocol
import Testing
@testable import SandboxProbe

/// A scanner on USB as docs/PROTOCOL.md describes it: it takes no write while it holds a reply, a read shorter than the
/// transfer loses it, and during a scan anything but `IMG `, `CAN ` and `FIN ` wedges it.
private final class FakeScanner: BulkPipes {
    enum State { case idle, commandMode, scanning(pollsLeft: Int), wedged }
    var state = State.idle
    /// Transfers waiting to be read.
    var held: [Data] = []
    var sent: [String] = []
    var infoBody = Data("#PRDh007FF-680W\0#S/Nh00AX0AB000000\0\0".utf8)
    var ignoresCancel = false
    /// Reads shorter than the transfer. On the scanner each one stalls the pipe.
    var overruns = 0
    private var expectedParameters = 0

    func write(_ data: Data, timeout: UInt32) throws {
        if case .wedged = state { throw ProbeError.timedOut }
        guard held.isEmpty else { throw ProbeError.timedOut }
        let text = data == ESCI2.enterCommandMode ? "FS X" : String(decoding: data, as: UTF8.self)
        sent.append(text)
        if expectedParameters > 0 {
            #expect(data.count == expectedParameters)
            expectedParameters = 0
            return held = [header("PARA", fields: "#parOK  ")]
        }
        let command = String(text.prefix(4))
        switch (state, command) {
        case (.scanning(let left), "IMG "):
            if left > 0 {
                state = .scanning(pollsLeft: left - 1)
                held = [header("IMG ", body: 1024, fields: "#typIMGA"), Data(count: 1024)]
            } else {
                held = [header("IMG ")]
            }
        case (.scanning, "CAN "): held = [header("CAN ")]
        case (.scanning, "FIN "):
            if !ignoresCancel { state = .idle }
            held = [header("FIN ")]
        case (.scanning, _): state = .wedged
        case (.idle, "FS X"):
            state = .commandMode
            held = [Data([ESCI2.acknowledge])]
        case (.idle, _): held = [Data([0x15])]
        case (.commandMode, "INFO"): held = [header("INFO", body: infoBody.count), infoBody]
        case (.commandMode, "STAT"): held = [header("STAT")]
        case (.commandMode, "PARA"): expectedParameters = Int(text.suffix(7), radix: 16) ?? 0
        case (.commandMode, "FIN "):
            state = .idle
            held = [header("FIN ")]
        case (.commandMode, _): held = [header("INVD")]
        case (.wedged, _): break
        }
    }

    func read(maxLength: Int, timeout: UInt32) throws -> Data {
        guard !held.isEmpty else { throw ProbeError.timedOut }
        let transfer = held.removeFirst()
        guard transfer.count <= maxLength else {
            overruns += 1
            throw ProbeError.system(call: "read", code: Int32(bitPattern: 0xE000_02E8))
        }
        return transfer
    }

    private func header(_ command: String, body: Int = 0, fields: String = "") -> Data {
        let length = String(body, radix: 16, uppercase: true)
        let text = command + "x" + String(repeating: "0", count: 7 - length.count) + length + fields
        return Data(text.padding(toLength: 64, withPad: "#---", startingAt: 0).utf8)
    }
}

/// The transfer rules, on a fake: these touch no USB.
@Suite struct BulkScannerTests {
    private let image = "IMG x0000000"

    @Test func aFreeScannerGetsOnlyImagePollsBeforeCommandMode() throws {
        let fake = FakeScanner(), scanner = BulkScanner(pipes: fake)
        #expect(try scanner.endInterruptedScan() == false)
        #expect(fake.sent == [image])
        try scanner.enterCommandMode()
        #expect(fake.sent == [image, "FS X"])
    }

    /// Reads what the dead session left, polls to the end of the page and only then cancels and finishes.
    @Test func anInterruptedScanIsEndedWithScanCommandsOnly() throws {
        let fake = FakeScanner(), scanner = BulkScanner(pipes: fake)
        fake.state = .scanning(pollsLeft: 3)
        fake.held = [Data(count: 1 << 20)]
        #expect(try scanner.endInterruptedScan() == true)
        #expect(fake.sent == Array(repeating: image, count: 4) + ["CAN x0000000", "FIN x0000000", image])
        #expect(fake.overruns == 0)
        try scanner.enterCommandMode()
    }

    @Test func aScanThatCannotBeEndedStopsTheProbe() {
        let fake = FakeScanner()
        fake.state = .scanning(pollsLeft: 0)
        fake.ignoresCancel = true
        #expect(throws: ProbeError.stillScanning) { try BulkScanner(pipes: fake).endInterruptedScan() }
        #expect(!fake.sent.contains("FS X"))
    }

    @Test func infoReadsTheWholeBody() throws {
        let fake = FakeScanner(), scanner = BulkScanner(pipes: fake)
        try scanner.enterCommandMode()
        let body = try scanner.command(.info).body
        #expect(ScannerInfo(fields: ESCI2Fields(parsing: body)).productName == "FF-680W")
        #expect(try scanner.command(.status).body.isEmpty)
        #expect(fake.held.isEmpty)
    }

    @Test func aParameterBlockIsItsOwnTransfer() throws {
        let fake = FakeScanner(), scanner = BulkScanner(pipes: fake)
        try scanner.enterCommandMode()
        let reply = try scanner.command(.parameters, parameters: Data("#COLC024".utf8))
        #expect(reply.header.parametersAccepted)
        #expect(fake.sent == ["FS X", "PARAx0000008", "#COLC024"])
    }

    @Test func otherAnswersAreErrors() throws {
        let fake = FakeScanner(), scanner = BulkScanner(pipes: fake)
        #expect(throws: ProbeError.unexpectedReply("0x15")) { try scanner.command(.status) }
        try scanner.enterCommandMode()
        #expect(throws: ProbeError.unexpectedReply("INVD")) { try scanner.command(.capabilities) }
    }

    @Test func aReplyLongerThanAHeaderIsLeftOver() {
        struct Stale: BulkPipes {
            func write(_ data: Data, timeout: UInt32) throws {}
            func read(maxLength: Int, timeout: UInt32) throws -> Data { Data(count: min(maxLength, 5000)) }
        }
        #expect(throws: ProbeError.staleReply(bytes: 5000)) { try BulkScanner(pipes: Stale()).command(.info) }
    }
}

/// How the cancelled Start read is judged, and the error texts.
@Suite struct IOUSBLibResultTests {
    private func result(armed: UInt32 = 0, early: Bool = false, aborted: UInt32 = 0, completed: Bool = true,
                        completion: UInt32 = 0) -> probe_usb_interrupt {
        probe_usb_interrupt(armed: Int32(bitPattern: armed), endedEarly: early, aborted: Int32(bitPattern: aborted),
                            completed: completed, completion: Int32(bitPattern: completion))
    }

    @Test func onlyAReadThatEndedAsAbortedCounts() throws {
        #expect(try IOUSBLibPipes.describe(result(completion: 0xE000_02EB), packetSize: 8).contains("8-byte"))
        for bad in [result(armed: 0xE000_02E2, completed: false), result(early: true),
                    result(early: true, completion: 0xE000_02ED), result(aborted: 0xE000_02C2, completion: 0xE000_02EB),
                    result(completed: false), result()] {
            #expect(throws: ProbeError.self) { try IOUSBLibPipes.describe(bad, packetSize: 8) }
        }
    }

    /// The question IOUSBHost's one code can't answer.
    @Test func aHeldInterfaceReadsDifferentlyFromARefusal() {
        let held = ProbeError.system(call: "USBInterfaceOpen", code: Int32(bitPattern: 0xE000_02C5))
        let refused = ProbeError.system(call: "USBInterfaceOpen", code: Int32(bitPattern: 0xE000_02E2))
        #expect(clean(held) == "USBInterfaceOpen 0xe00002c5 (exclusive access: another program holds it)")
        #expect(clean(refused) == "USBInterfaceOpen 0xe00002e2 (not permitted)")
    }

    /// Service 0 is no device: this goes through the C layer without USB.
    @Test func openingNothingFails() {
        #expect(throws: ProbeError.self) { try IOUSBLibPipes(service: 0) }
    }

    @Test func theSerialNumberIsHidden() {
        #expect(hide("X0AB000000", in: "error X0AB000000") == "error <serial>")
        #expect(hide(nil, in: "ready") == "ready")
    }
}

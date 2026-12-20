#if os(macOS) || os(iOS)
import Foundation
import os
import PhastPhotoProtocol
import PhastPhotoTesting
import Testing

@testable import PhastPhotoScanner

/// A scripted stand-in for the USB bulk endpoints. Reads pop queued replies; a queued `nil` is a timeout and
/// ``stale`` is an overrun (leftover data). The first `failingWrites` writes time out (a scanner holding a reply
/// that nobody read). Each call's timeout is kept in ``timeouts``. A `fresh` scanner (the default) first answers
/// the transport's check for an interrupted session: nothing pending, a one-byte NAK to `IMG `, nothing more.
private actor FakePipes: USBPipes {
    enum Event: Equatable {
        case write(Data)
        case read(Int)
        case reset
        case reclaim
        case release
    }

    private(set) var events: [Event] = []
    private(set) var timeouts: [Duration?] = []
    private var replies: [Data?]
    private var failingWrites: Int

    static let freshProbe: [Data?] = [nil, Data([0x15]), nil]
    nonisolated static let probeEvents: [Event] = [
        .read(USBTransport.drainLength), .write(Data("IMG x0000000".utf8)),
        .read(USBTransport.drainLength), .read(USBTransport.drainLength),
    ]
    private let fresh: Bool

    init(replies: [Data?] = [], failingWrites: Int = 0, fresh: Bool = true) {
        self.replies = (fresh ? Self.freshProbe : []) + replies
        self.failingWrites = failingWrites
        self.fresh = fresh
    }

    /// The events after the check for an interrupted session (all of them for a scanner that isn't fresh).
    var afterProbe: [Event] {
        guard fresh, events.starts(with: Self.probeEvents) else { return events }
        return Array(events.dropFirst(Self.probeEvents.count))
    }

    static let stale = Data("stale data marker".utf8)

    func write(_ data: Data, timeout: Duration?) async throws {
        events.append(.write(data))
        timeouts.append(timeout)
        if failingWrites > 0 { failingWrites -= 1; throw ScannerError.timedOut }
    }

    func read(maxLength: Int, timeout: Duration?) async throws -> Data {
        events.append(.read(maxLength))
        timeouts.append(timeout)
        guard !replies.isEmpty, let reply = replies.removeFirst() else { throw ScannerError.timedOut }
        if reply == Self.stale { throw USBStaleData() }
        return reply
    }

    func resetDevice() async throws { events.append(.reset) }
    private var cancelReclaim = false
    func cancelNextReclaim() { cancelReclaim = true }
    func reclaim() async throws {
        events.append(.reclaim)
        if cancelReclaim {
            cancelReclaim = false
            withUnsafeCurrentTask { $0?.cancel() }
        }
    }
    func release() async { events.append(.release) }

    private var buttonPackets: [Data] = []
    private(set) var buttonReads = 0
    func press(_ packets: [Data]) { buttonPackets += packets }
    /// The queued packets, then a wait that only cancelling ends, as a real interrupt read waits for a press.
    func readButton(onReady: @escaping @Sendable () -> Void) async throws -> Data {
        onReady()
        buttonReads += 1
        if !buttonPackets.isEmpty { return buttonPackets.removeFirst() }
        try await Task.sleep(for: .seconds(3600))
        throw ScannerError.timedOut
    }
}

private func transport(over pipes: FakePipes) -> USBTransport {
    USBTransport(timeout: .seconds(1), settleDelay: .zero) { pipes }
}

@Suite(.timeLimit(.minutes(1))) struct USBTransportTests {
    private let header = Data("INFOx0000000".utf8)  // 12 bytes of command header
    private let params = Data([0x01, 0x02, 0x03])

    @Test func maintenanceWritesUseSeparateBulkTransfers() async throws {
        func reply(_ command: String, _ body: String = "", fields: String = "") -> [Data] {
            let header = SimulatedScanner.header(command, bodyLength: body.utf8.count, fields: fields)
            return body.isEmpty ? [header] : [header, Data(body.utf8)]
        }
        let ack = Data([ESCI2.acknowledge])
        var replies = [ack] + reply("INFO", "#PRDh007FF-680W\0")
        let counts = "#ADFSCNTi0000021#ADFDCNTi0000034"
        var current = "#ADFRKITx0000008#SAVd010#POFd000"
        let changes = ["#ADFRKITx0000008#SAVd011#POFd000", "#ADFRKITx0000008#SAVd011#POFd030",
                       "#ADFRKITx0000000#SAVd011#POFd030"]
        for updated in changes {
            replies += reply("FIN ") + [ack]
            replies += reply("INFO", "#ADFRKITx0030D40")
            replies += reply("CAPA", "#SAVRANGd001d120#POFLISTd000d030#ADFRKITx0000000xFFFFFFF")
            replies += reply("RESA", counts + current)
            replies += reply("PARA", fields: "#parOK  ")
            replies += reply("RESA", counts + updated)
            replies += reply("FIN ") + [ack]
            current = updated
        }
        replies += reply("FIN ")
        let pipes = FakePipes(replies: replies)
        try await ScannerSession.withSession(transport: transport(over: pipes)) { session in
            try await session.setSleepTimer(minutes: 11)
            try await session.setPowerOffTimer(minutes: 30)
            let report = try await session.resetRollerCounter(expectedCount: 8)
            #expect(report.rollerKit?.used == 0 && report.counts?.feederSheets == 55)
            #expect(report.power?.sleepMinutes == 11 && report.power?.powerOffMinutes == 30)
        }
        let transfers = await pipes.afterProbe.compactMap { event -> String? in
            guard case .write(let data) = event else { return nil }
            let text = String(decoding: data, as: UTF8.self)
            return text.hasPrefix("PARA") || text.hasPrefix("#") ? text : nil
        }
        #expect(transfers == ["PARAx0000008", "#SAVd011", "PARAx0000008", "#POFd030",
                              "PARAx0000010", "#ADFRKITx0000000"])
    }

    @Test func buttonPacketsBecomeEventsBesideBulkTransfers() async throws {
        let start = Data([1, 1, 0, 0, 0, 0, 0, 0]), stop = Data([2, 0, 0, 0, 0, 0, 0, 0]), odd = Data([9, 9])
        let pipes = FakePipes(replies: [Data([0x06])])
        await pipes.press([start, stop, odd])
        let usb = transport(over: pipes)
        try await usb.open()
        var seen: [ScanButtonEvent] = []
        for try await event in usb.scanButtonEvents() {
            seen.append(event)
            if seen.count == 3 { break }  // stopping the consumer ends the wait
        }
        #expect(seen == [.start, .stop, .unknown(odd)])
        // listening sent nothing, and the transport still talks
        #expect(await pipes.events.isEmpty)
        #expect(try await usb.transfer([ESCI2.enterCommandMode], replyLength: 1) == Data([0x06]))
    }

    @Test func buttonStreamEndsQuietlyOnCloseAndFailsWhenNotOpen() async throws {
        let pipes = FakePipes()
        let usb = transport(over: pipes)
        await #expect(throws: ScannerError.self) { for try await _ in usb.scanButtonEvents() {} }

        try await usb.open()
        let listener = Task { () -> Int in
            var count = 0
            for try await _ in usb.scanButtonPackets() { count += 1 }
            return count
        }
        // Closing before the listener starts would test the unopened case again.
        #expect(try await eventually { await pipes.buttonReads == 1 })
        await usb.close()
        listener.cancel()  // FakePipes' wait ends only by cancelling; a real read ends when the interface goes
        #expect(try await listener.value == 0)
    }

    @Test(arguments: ScanSettings.Profile.allCases)
    func startReportAllowsScanWithProfile(_ profile: ScanSettings.Profile) async throws {
        let pipes = FakePipes(replies: [Data([0x06]), Data("STATx0000000".utf8), Data("PARAx0000000#parOK  ".utf8),
                                        Data("TRDTx0000000".utf8), Data("INVDx0000000".utf8), Data("FIN x0000000".utf8)])
        await pipes.press([Data([2, 0, 0, 0, 0, 0, 0, 0]), Data([1, 2, 0, 0, 0, 0, 0, 0]),
                           Data([1, 1, 0, 0, 0, 0, 0, 0])])
        let usb = transport(over: pipes)
        try await usb.open()
        try await usb.waitForStart()
        #expect(await pipes.buttonReads == 3)
        #expect(await pipes.events.isEmpty)

        var settings = ScanSettings(profile: profile)
        settings.cropMargin = -5
        settings.colorMode = .green
        try await ScannerSession.withSession(transport: usb, requiredModel: .unchecked) { session in
            try await session.scan(settings) { _ in }
        }
        #expect(await pipes.afterProbe.contains(.write(settings.parameterBlock())))
        #expect(await pipes.events.last == .release)
    }

    @Test func oneStartReadsBothSidesOfTwoSheets() async throws {
        var replies: [Data?] = [Data([0x06]), Self.reply("STATx0000000"), Self.reply("PARAx0000000#parOK  "),
                                Self.reply("TRDTx0000000")]
        for (index, side) in ["A", "B", "A", "B"].enumerated() {
            let jpeg = fakeScanJPEG(seed: UInt8(index))
            let last = index == 3 ? "#lftd000" : ""
            replies.append(SimulatedScanner.header("IMG ", bodyLength: jpeg.count, fields: "#typIMG\(side)"))
            replies.append(jpeg)
            replies.append(Self.reply("IMG x0000000#peni0002550i0001200#typIMG\(side)\(last)"))
        }
        replies.append(Self.reply("FIN x0000000"))
        let pipes = FakePipes(replies: replies)
        let start = Data([1, 1, 0, 0, 0, 0, 0, 0])
        await pipes.press([Data([2, 0, 0, 0, 0, 0, 0, 0]), start, start])
        let usb = transport(over: pipes)
        let log = PageLog()
        let ready = OSAllocatedUnfairLock(initialState: 0)
        let events = OSAllocatedUnfairLock(initialState: [ScanButtonEvent]())
        let summary = try await usb.withStart(onReady: { ready.withLock { $0 += 1 } },
                                              onEvent: { event in events.withLock { $0.append(event) } }) { supplied in
            #expect(supplied === usb)
            #expect(await pipes.events.isEmpty)
            return try await ScannerSession.withSession(transport: supplied, requiredModel: .unchecked) { session in
                try await session.scan(.documentDefaults) { log.append($0) }
            }
        }
        #expect(ready.withLock { $0 } == 1)
        #expect(events.withLock { $0 } == [.stop, .start])
        #expect(summary.pageCount == 4)
        #expect(log.all.map(\.side) == [.a, .b, .a, .b])
        #expect(log.all.map(\.index) == [0, 0, 1, 1])
        #expect(await pipes.buttonReads == 2)
        #expect(await pipes.events.filter { $0 == .release }.count == 1)
    }

    @Test func manualTakeoverAfterCancellationAndFailedBatch() async throws {
        let pipes = FakePipes()
        let usb = transport(over: pipes)
        let wait = Task {
            try await usb.withStart(onReady: {}, onEvent: { _ in }) { _ in Issue.record("Unexpected Start") }
        }
        #expect(try await eventually { await pipes.buttonReads == 1 })
        wait.cancel()
        await #expect(throws: CancellationError.self) { try await wait.value }
        #expect(await pipes.events == [.release])
        try await usb.open()
        await usb.close()
        await pipes.press([Data([1, 1, 0, 0, 0, 0, 0, 0])])
        await #expect(throws: ScannerError.self) {
            try await usb.withStart(onReady: {}, onEvent: { _ in }) { _ in throw ScannerError.timedOut }
        }
        #expect(await pipes.events == [.release, .release, .release])
    }

    @Test func waitingForStartCanBeCancelled() async throws {
        let pipes = FakePipes()
        let usb = transport(over: pipes)
        try await usb.open()
        let wait = Task { try await usb.waitForStart() }
        let reading = try await eventually { await pipes.buttonReads == 1 }
        wait.cancel()
        #expect(reading)
        await #expect(throws: CancellationError.self) { try await wait.value }
        #expect(await pipes.events.isEmpty)
        await usb.close()
    }

    @Test func constantsMatchUpstream() {
        #expect(USBTransport.vendorID == 0x04B8)
        #expect(USBTransport.productID == 0x016B)
        #expect(USBTransport.interfaceNumber == 0)
        #expect(USBTransport.bulkOut == 0x01)
        #expect(USBTransport.bulkIn == 0x82)
        #expect(transport(over: FakePipes()).pollInterval == .milliseconds(5))
        // every listed ESC/I-2 model is looked for, the FF-680W first
        #expect(USBTransport.productIDs.first == 0x016B && USBTransport.productIDs == ScannerModel.usbProductIDs)
        #expect(USBEndpoints.ff680w == USBEndpoints(bulkOut: 0x01, bulkIn: 0x82, interruptIn: 0x83))
    }

    /// Endpoints come from the interface's descriptors (`bEndpointAddress`, `bmAttributes`): the first bulk pair and
    /// interrupt IN, whatever their addresses. Untested on models other than the FF-680W.
    @Test func endpointsAreReadFromTheDescriptors() {
        #expect(USBEndpoints(choosingFrom: [(0x01, 0x02), (0x82, 0x02), (0x83, 0x03)]) == .ff680w)
        #expect(USBEndpoints(choosingFrom: [(0x81, 0x02), (0x82, 0x01), (0x02, 0x02), (0x03, 0x02)])
                == USBEndpoints(bulkOut: 0x02, bulkIn: 0x81, interruptIn: nil))
        #expect(USBEndpoints(choosingFrom: [(0x83, 0x03), (0x01, 0x02)]) == nil)  // no bulk IN
        #expect(USBEndpoints(choosingFrom: []) == nil)
    }

    /// The first vendor-specific interface, else interface 0: an all-in-one's printer (class 7) and storage (class 8)
    /// interfaces are passed over.
    @Test func scannerInterfaceIsTheVendorSpecificOne() {
        #expect(USBTransport.scannerInterface(among: [(0, 0xFF)]) == 0)
        #expect(USBTransport.scannerInterface(among: [(2, 8), (0, 7), (1, 0xFF)]) == 1)
        #expect(USBTransport.scannerInterface(among: [(1, 7), (0, 6)]) == 0)
        #expect(USBTransport.scannerInterface(among: [(2, 8), (1, 7)]) == 1)
        #expect(USBTransport.scannerInterface(among: []) == nil)
    }

    @Test func eachChunkIsItsOwnBulkWrite() async throws {
        let pipes = FakePipes(replies: [Data([0x06]), Data(count: 64)])
        let t = transport(over: pipes)
        try await t.open()
        _ = try await t.transfer([Data([0x1C, 0x58])], replyLength: 1)
        let reply = try await t.transfer([header, params], replyLength: 64)
        #expect(reply.count == 64)
        // a fresh scanner: the check for an interrupted session, then FS X; header and parameter block are
        // separate transfers, then one read (the first one has room for anything)
        #expect(await pipes.events.starts(with: FakePipes.probeEvents))
        #expect(await pipes.afterProbe == [
            .write(Data([0x1C, 0x58])), .read(USBTransport.drainLength),
            .write(header), .write(params), .read(64),
        ])
    }

    @Test func emptyChunksSendNothingAndOnlyRead() async throws {
        let body = Data(repeating: 7, count: 100)
        let pipes = FakePipes(replies: [Data([0x06]), body, body])
        let t = transport(over: pipes)
        try await t.open()
        _ = try await t.transfer([Data([0x1C, 0x58])], replyLength: 1)
        #expect(try await t.transfer([], replyLength: 100) == body)
        #expect(try await t.transfer([Data(), Data()], replyLength: 100) == body)
        #expect(await pipes.afterProbe.dropFirst(2) == [.read(100), .read(100)])
    }

    @Test func replyIsNeverLongerThanAsked() async throws {
        let pipes = FakePipes(replies: [Data([0x06]), Data(repeating: 1, count: 10)])
        let t = transport(over: pipes)
        try await t.open()
        _ = try await t.transfer([Data([0x1C, 0x58])], replyLength: 1)
        #expect(try await t.transfer([header], replyLength: 4).count == 4)
    }

    @Test func shortRepliesPassThrough() async throws {
        let pipes = FakePipes(replies: [Data([0x06]), Data(repeating: 1, count: 10)])
        let t = transport(over: pipes)
        try await t.open()
        _ = try await t.transfer([Data([0x1C, 0x58])], replyLength: 1)
        #expect(try await t.transfer([], replyLength: 64).count == 10)
    }

    @Test func transferBeforeOpenFails() async {
        let t = transport(over: FakePipes())
        await #expect(throws: ScannerError.self) { try await t.transfer([Data([1])], replyLength: 1) }
    }

    private let fsX = Data([0x1C, 0x58])
    private static let can = Data("CAN x0000000".utf8), fin = Data("FIN x0000000".utf8)
    private let drain = USBTransport.drainLength

    private static func reply(_ text: String) -> Data {
        let d = Data(text.utf8)
        return d + Data(repeating: 0x23, count: max(0, 64 - d.count))
    }
    private static let img = Data("IMG x0000000".utf8)

    /// As seen on the FF-680W after a scan was killed mid-page (29 Nov 2026): the dead session's last `IMG ` reply
    /// is still waiting. The check finds it before any command; `IMG ` polls finish the page (`#pen`, then a reply
    /// with no `#typ`), `CAN ` and `FIN ` end the scan, and only then FS X. No reset.
    @Test func interruptedScanIsEndedWithCancelAndFinish() async throws {
        let pipes = FakePipes(replies: [
            Self.reply("IMG x0000002#typIMGA"), Data([0xFF, 0xD9]), nil,   // drained: the dead session's reply
            Self.reply("IMG x0000000#peni0001888i0001341#typIMGA"),       // the page ends
            Self.reply("IMG x0000000"),                                    // nothing in flight
            Self.reply("CAN x0000000"), Self.reply("FIN x0000000"), Data([0x06]),
        ], fresh: false)
        let t = transport(over: pipes)
        try await t.open()
        #expect(try await t.transfer([fsX], replyLength: 1) == Data([0x06]))
        #expect(await pipes.events == [
            .read(drain), .read(drain), .read(drain),   // the reply, its body, then nothing
            .write(Self.img), .read(drain), .write(Self.img), .read(drain),
            .write(Self.can), .read(drain), .write(Self.fin), .read(drain),
            .write(fsX), .read(drain),
        ])
    }

    /// Idle mid-page, nothing waiting: FS X now would get `UNKN` and wedge it (seen on the scanner). `IMG `
    /// finds the scan instead, and FS X goes only after `FIN `.
    @Test func idleMidScanIsFoundWithIMG() async throws {
        let pipes = FakePipes(replies: [
            nil, Self.reply("IMG x0000003#typIMGA"), Data([1, 2, 3]),        // the check: a scan is running
            nil, Self.reply("IMG x0000000#peni0001888i0001341#typIMGA"), Self.reply("IMG x0000000"),
            Self.reply("CAN x0000000"), Self.reply("FIN x0000000"), Data([0x06]),
        ], fresh: false)
        let t = transport(over: pipes)
        try await t.open()
        #expect(try await t.transfer([fsX], replyLength: 1) == Data([0x06]))
        let events = await pipes.events
        #expect(events.firstIndex(of: .write(fsX))! > events.firstIndex(of: .write(Self.fin))!)
        #expect(!events.contains(.reset))
    }

    /// Command mode left open (no `FIN `): `IMG ` gets `INVD`, so the session is closed before FS X, which would
    /// get `UNKN` there.
    @Test func commandModeLeftOpenIsClosedFirst() async throws {
        let pipes = FakePipes(replies: [
            nil, Self.reply("INVDx0000000"),                    // the check: in command mode
            nil, Self.reply("INVDx0000000"),                    // drain; one poll: no scan
            Self.reply("INVDx0000000"), Self.reply("FIN x0000000"), Data([0x06]),
        ], fresh: false)
        let t = transport(over: pipes)
        try await t.open()
        #expect(try await t.transfer([fsX], replyLength: 1) == Data([0x06]))
        #expect(await pipes.events.suffix(6) == [.write(Self.can), .read(drain), .write(Self.fin), .read(drain), .write(fsX), .read(drain)])
    }

    /// The first read gets the dead session's 64-byte reply instead of our one byte: read whole (no overrun, which
    /// would stall the pipe), it counts as leftovers, and the scan is ended the same way. A body that comes after
    /// its header is read before the next poll.
    @Test func aLongFirstReplyIsLeftovers() async throws {
        let pipes = FakePipes(replies: [
            Self.reply("IMG x0000002#typIMGA"), Data([0xFF, 0xD9]), nil,
            Self.reply("IMG x0000003#typIMGA"), Data([1, 2, 3]),           // header, then its body
            Self.reply("IMG x0000000"),
            Self.reply("CAN x0000000"), Self.reply("FIN x0000000"), Data([0x06]),
        ])
        let t = transport(over: pipes)
        try await t.open()
        #expect(try await t.transfer([fsX], replyLength: 1) == Data([0x06]))
        let events = await pipes.afterProbe
        #expect(!events.contains(.reset))
        #expect(events.filter { $0 == .write(Self.img) }.count == 2 && events.suffix(2) == [.write(fsX), .read(1)])
    }

    /// Outside a scan `IMG ` gets no ESC/I-2 header (a one-byte NAK) or `INVD`: polling stops at once.
    @Test(arguments: [Data([0x15]), reply("INVDx0000000")])
    func pollingStopsWhenNoScanIsRunning(answer: Data) async throws {
        let pipes = FakePipes(replies: [nil, nil, answer, Self.reply("CAN x0000000"), Self.reply("FIN x0000000"), Data([0x06])])
        let t = transport(over: pipes)
        try await t.open()
        #expect(try await t.transfer([fsX], replyLength: 1) == Data([0x06]))
        #expect(await pipes.afterProbe.filter { $0 == .write(Self.img) }.count == 1)
    }

    /// Leftover data (an overrun) on the first transfer is the same state: drained, cancelled, retried.
    @Test func staleDataEnteringCommandModeEndsTheScan() async throws {
        let pipes = FakePipes(replies: [FakePipes.stale, Data(count: 100), nil, Self.reply("IMG x0000000"),
                                        Self.reply("CAN x0000000"), Self.reply("FIN x0000000"), Data([0x06])])
        let t = transport(over: pipes)
        try await t.open()
        #expect(try await t.transfer([fsX], replyLength: 1) == Data([0x06]))
        #expect(await !pipes.events.contains(.reset))
    }

    /// When the scanner won't take `CAN `, a device reset (upstream's `_enter_usb`) is the last resort.
    @Test func resetIsTheLastResort() async throws {
        // the first reply times out, nothing to drain, IMG gets no answer; after the reset the scanner answers
        let pipes = FakePipes(replies: [nil, nil, nil, Data([0x06])])
        let t = transport(over: pipes)
        try await t.open()
        #expect(try await t.transfer([fsX], replyLength: 1) == Data([0x06]))
        #expect(await pipes.afterProbe == [
            .write(fsX), .read(drain),
            .read(drain), .write(Self.img), .read(drain),
            .reset, .reclaim,
            .write(fsX), .read(1),
        ])
    }

    /// No answer even after the reset: say what the user can do.
    @Test func noAnswerAfterTheResetSaysSwitchOffAndOn() async throws {
        let pipes = FakePipes(replies: [nil, nil])
        let t = transport(over: pipes)
        try await t.open()
        await #expect {
            try await t.transfer([fsX], replyLength: 1)
        } throws: { error in
            guard case ScannerError.connectionFailed(let message) = error else { return false }
            return message == USBTransport.notAnsweringMessage
        }
        #expect(await pipes.events.filter { $0 == .reset }.count == 1)
        #expect(USBTransport.notAnsweringMessage.contains("switch the scanner off and on"))
    }

    /// Later in a session an overrun is a clear error and no reset; after the reset it is too.
    @Test func laterStaleDataIsAnErrorWithoutReset() async throws {
        for (replies, resets) in [([Data([0x06]), FakePipes.stale], 0), ([nil, nil, nil, FakePipes.stale], 1)] {
            let pipes = FakePipes(replies: replies)
            let t = transport(over: pipes)
            try await t.open()
            do {
                _ = try await t.transfer([fsX], replyLength: 1)
                _ = try await t.transfer([fsX], replyLength: 1)
                Issue.record("no error")
            } catch {
                guard case ScannerError.connectionFailed(let message) = error else {
                    Issue.record("\(error)")
                    continue
                }
                #expect(message == USBTransport.staleDataMessage)
            }
            #expect(await pipes.events.filter { $0 == .reset }.count == resets)
        }
    }

    /// The first transfer gives up quickly (a waiting reply only delays recovery); later ones use the full timeout.
    @Test func onlyTheFirstTransferUsesTheShortTimeout() async throws {
        let pipes = FakePipes(replies: [Data([0x06]), Data(count: 64)])
        let t = USBTransport(timeout: .seconds(60), settleDelay: .zero) { pipes }
        try await t.open()
        _ = try await t.transfer([fsX], replyLength: 1)
        _ = try await t.transfer([header], replyLength: 64)
        #expect(await pipes.timeouts == Array(repeating: .milliseconds(300), count: 4) + [.seconds(5), .seconds(5), nil, nil])
        #expect(USBTransport(timeout: .seconds(1), settleDelay: .zero) { pipes }.firstTransferTimeout == .seconds(1))
    }

    @Test func laterTimeoutsDoNotReset() async throws {
        let pipes = FakePipes(replies: [Data([0x06]), nil])
        let t = transport(over: pipes)
        try await t.open()
        _ = try await t.transfer([Data([0x1C, 0x58])], replyLength: 1)
        await #expect(throws: ScannerError.self) { try await t.transfer([header], replyLength: 64) }
        #expect(await !pipes.events.contains(.reset))
    }

    @Test func explicitResetWaitsThenReclaims() async throws {
        let pipes = FakePipes()
        let t = transport(over: pipes)
        try await t.open()
        try await t.reset()
        #expect(await pipes.events == [.reset, .reclaim])
        #expect(USBTransport(timeout: .seconds(1)).settleDelay == .seconds(2))
    }

    @Test func closeReleasesOnceAndOpenIsRepeatable() async throws {
        let pipes = FakePipes()
        let t = transport(over: pipes)
        try await t.open()
        try await t.open()  // already open: no second claim
        await t.close()
        await t.close()
        #expect(await pipes.events == [.release])
        await #expect(throws: ScannerError.self) { try await t.reset() }
    }

    @Test func openFailureNamesTheCause() async {
        let t = USBTransport(timeout: .seconds(1), settleDelay: .zero) {
            throw ScannerError.connectionFailed(USBTransport.interfaceInUseMessage)
        }
        await #expect {
            try await t.open()
        } throws: { error in
            guard case ScannerError.connectionFailed(let message) = error else { return false }
            return message.contains("Epson Scan")
        }
        #expect(USBTransport.notPluggedInMessage.contains("plugged all the way in"))
    }

    /// The drain buffer must fit the iPad driver's transfer limit (`PPUSB_MAX_TRANSFER`, 1 MiB): a larger read is
    /// refused there with kIOReturnBadArgument, and every first transfer would fail.
    @Test func drainFitsTheDriversTransferLimit() {
        #expect(USBTransport.drainLength == 1 << 20)
    }

    #if os(macOS)
    /// Pulling the cable mid-scan gave IOUSBHost's raw "Unable to send IO." (kIOReturnAborted): it reads as
    /// unplugged. Timeouts and overruns keep their meaning; other errors pass through.
    @Test func ioUSBHostErrorsAreMapped() {
        func error(_ code: UInt32) -> NSError { NSError(domain: "IOUSBHostErrorDomain", code: Int(Int32(bitPattern: code))) }
        guard case ScannerError.connectionFailed(let message) = IOUSBHostPipes.mapped(error(0xE000_02EB)) else {
            Issue.record("aborted isn't a disconnect")
            return
        }
        #expect(message == USBTransport.disconnectedMessage)
        guard case ScannerError.timedOut = IOUSBHostPipes.mapped(error(0xE000_02D6)) else { Issue.record("timeout"); return }
        #expect(IOUSBHostPipes.mapped(error(0xE000_02E8)) is USBStaleData)
        #expect(IOUSBHostPipes.mapped(error(0xE000_5000)) is USBStaleData)  // a stalled pipe after an overrun
        #expect((IOUSBHostPipes.mapped(error(0xE000_02BC)) as NSError).code == Int(Int32(bitPattern: 0xE000_02BC)))
    }

    /// USB matching only accepts whole key combinations: an interface also needs `bConfigurationValue`, or
    /// nothing matches and the scanner looks unplugged (found on the first Mac USB run).
    @Test func interfaceMatchingIncludesTheConfiguration() {
        let interface = IOUSBHostPipes.matching("IOUSBHostInterface", interface: 0) as NSDictionary
        #expect(interface["bConfigurationValue"] as? Int == 1)
        #expect(interface["bInterfaceNumber"] as? Int == 0)
        #expect(interface["idVendor"] as? Int == 0x04B8 && interface["idProduct"] as? Int == 0x016B)
        let device = IOUSBHostPipes.matching("IOUSBHostDevice", interface: nil) as NSDictionary
        #expect(device["bConfigurationValue"] == nil && device["bInterfaceNumber"] == nil)
        let other = IOUSBHostPipes.matching("IOUSBHostDevice", productID: 0x0155, interface: nil) as NSDictionary
        #expect(other["idProduct"] as? Int == 0x0155)
    }
    #endif

    @Test func connectionMessagesEndWithOneFullStop() {
        #expect(ScannerError.connectionFailed("in use. Try again.").localizedDescription.hasSuffix("again."))
        #expect(!ScannerError.connectionFailed("in use. Try again.").localizedDescription.hasSuffix(".."))
        #expect(ScannerError.connectionFailed("no route").localizedDescription.hasSuffix("route."))
    }

    @Test func drivesAScannerSessionOverFakePipes() async throws {
        // ScannerSession enters command mode through the transport: the ack comes back through the fake.
        // The model check (INFO) is off: this test is only about entering command mode.
        let pipes = FakePipes(replies: [Data([0x06])])
        let session = ScannerSession(transport: transport(over: pipes), requiredModel: nil)
        try await session.open()
        #expect(await pipes.afterProbe == [.write(Data([0x1C, 0x58])), .read(USBTransport.drainLength)])
    }
}
@Suite struct DriverKitIdentityTests {
    @Test func identityComesFromScannerAndReleasesClaim() async throws {
        let device = USBTransport.Attachment(id: 23, driverBundleID: "example.Driver", vendorID: 0x04B8,
                                             productID: 0x016B)
        let body = Data("#PRDh007FF-680W\0#S/Nh008TEST0001\0".utf8)
        let pipes = FakePipes(replies: [
            Data([ESCI2.acknowledge]), SimulatedScanner.header("INFO", bodyLength: body.count, fields: ""),
            body, SimulatedScanner.header("FIN ", bodyLength: 0, fields: "")
        ])
        let transport = USBTransport(timeout: .seconds(1), settleDelay: .zero) { pipes }
        let info = try await device.readInfo(using: transport)
        #expect(info.serialNumber == "TEST0001")
        #expect(info.productName == "FF-680W")
        #expect(await pipes.events.last == .release)
    }

    @Test func cancelledResetDropsDeadConnectionAndAllowsRecovery() async throws {
        let pipes = FakePipes()
        let usb = transport(over: pipes)
        try await usb.open()
        await pipes.cancelNextReclaim()
        let reset = Task { try await usb.reset() }
        await #expect(throws: CancellationError.self) { try await reset.value }
        #expect(await pipes.events == [.reset, .reclaim, .release])
        await #expect(throws: ScannerError.self) { try await usb.reset() }
        try await usb.open()
        try await usb.reset()
        await usb.close()
        #expect(await pipes.events == [.reset, .reclaim, .release, .reset, .reclaim, .release])
    }

    @Test func cancelledClaimReleasesAndCanOpenAgain() async throws {
        let pipes = FakePipes()
        let transport = USBTransport(timeout: .seconds(1), settleDelay: .zero) {
            if await pipes.events.isEmpty { withUnsafeCurrentTask { $0?.cancel() } }
            return pipes
        }
        let task = Task { try await transport.open() }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await pipes.events == [.release])
        try await transport.open()
        await transport.close()
        #expect(await pipes.events == [.release, .release])
    }
}
#endif

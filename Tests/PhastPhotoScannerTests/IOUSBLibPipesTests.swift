#if os(macOS)
import Foundation
import IOKit
import os
import PhastPhotoProtocol
import Testing

@testable import PhastPhotoScanner

/// A scripted interface. Like the real one it answers a button read on another thread, and an abort completes the
/// pending read with `kIOReturnAborted`.
private final class FakeInterface: IOUSBLibInterface, @unchecked Sendable {
    enum Call: Equatable { case write(Data, UInt32), read(Int, UInt32), clearStall, arm, abort, close }

    struct State {
        var calls: [Call] = []
        var reads: [(code: IOReturn, data: Data)] = []
        var writeCode = kIOReturnSuccess
        var armCode = kIOReturnSuccess
        var ignoresAbort = false
        var pending: (@Sendable (IOReturn, Data) -> Void)?
        /// Completions that came after `close()`: the real interface is freed by then.
        var lateCompletions = 0
    }
    let state = OSAllocatedUnfairLock(uncheckedState: State())
    let interruptPacketSize: Int

    init(interruptPacketSize: Int = 8, _ setUp: (inout State) -> Void = { _ in }) {
        self.interruptPacketSize = interruptPacketSize
        state.withLockUnchecked { setUp(&$0) }
    }

    var calls: [Call] { state.withLock { $0.calls } }
    var isArmed: Bool { state.withLock { $0.pending != nil } }

    func write(_ data: Data, timeoutMs: UInt32) -> IOReturn {
        state.withLock {
            $0.calls.append(.write(data, timeoutMs))
            return $0.writeCode
        }
    }

    func read(maxLength: Int, timeoutMs: UInt32) -> (code: IOReturn, data: Data) {
        state.withLock {
            $0.calls.append(.read(maxLength, timeoutMs))
            return $0.reads.isEmpty ? (kIOReturnTimeout, Data()) : $0.reads.removeFirst()
        }
    }

    func clearInStall() { state.withLock { $0.calls.append(.clearStall) } }

    func readInterrupt(completion: @escaping @Sendable (IOReturn, Data) -> Void) -> IOReturn {
        state.withLock {
            $0.calls.append(.arm)
            if $0.armCode == kIOReturnSuccess { $0.pending = completion }
            return $0.armCode
        }
    }

    func abortInterrupt() {
        let ignored = state.withLock {
            $0.calls.append(.abort)
            return $0.ignoresAbort
        }
        if !ignored { complete(kIOReturnAborted) }
    }

    func close() { state.withLock { $0.calls.append(.close) } }

    func complete(_ code: IOReturn, _ packet: Data = Data()) {
        let pending = state.withLock { state in
            let pending = state.pending
            state.pending = nil
            return pending
        }
        guard let pending else { return }
        DispatchQueue.global().async {
            self.state.withLock { if $0.calls.contains(.close) { $0.lateCompletions += 1 } }
            pending(code, packet)
        }
    }
}

private func claimed(_ interface: FakeInterface, abortGrace: DispatchTimeInterval = .seconds(10)) async throws -> IOUSBLibPipes {
    let pipes = IOUSBLibPipes(timeout: .seconds(60), abortGrace: abortGrace, openInterface: { interface },
                              reenumerate: { interface.state.withLock { $0.calls.append(.write(Data("reset".utf8), 0)) } })
    try await pipes.reclaim()
    return pipes
}

/// How a button read ended. Fails instead of waiting for ever, so that a read nobody ends can't hang the test run.
private func outcome(_ press: Task<Data, any Error>) async throws -> Result<Data, any Error> {
    let ended = OSAllocatedUnfairLock<Result<Data, any Error>?>(initialState: nil)
    Task {
        let result = await press.result
        ended.withLock { $0 = result }
    }
    _ = try await eventually { ended.withLock { $0 != nil } }
    return try #require(ended.withLock { $0 }, "the button read never ended")
}

private func isDisconnect(_ error: (any Error)?) -> Bool {
    guard case ScannerError.connectionFailed(let message)? = error else { return false }
    return message == USBTransport.disconnectedMessage
}

@Suite(.timeLimit(.minutes(1))) struct IOUSBLibPipesTests {
    private static let start = Data([1, 1, 0, 0, 0, 0, 0, 0])

    // MARK: The choice

    @Test func sandboxDecidesTheBackend() {
        #expect(USBTransport.Backend.preferred(sandboxed: true) == .ioUSBLib)
        #expect(USBTransport.Backend.preferred(sandboxed: false) == .ioUSBHost)
        // the test runner isn't sandboxed
        #expect(USBTransport.Backend.automatic == .ioUSBHost)
        #expect(USBTransport().backend == .ioUSBHost)
        #expect(USBTransport(backend: .ioUSBLib).backend == .ioUSBLib)
    }

    /// Each reason for a failed open has its own message; only an exclusive-access refusal blames another app.
    @Test func openErrorsNameTheCause() {
        func message(_ code: UInt32, usbAllowed: Bool) -> String {
            let error = IOUSBLibPipes.openError(IOReturn(bitPattern: code), call: "USBInterfaceOpen", usbAllowed: usbAllowed)
            guard case .connectionFailed(let message) = error else { return "" }
            return message
        }
        #expect(message(0xE000_02C5, usbAllowed: true) == USBTransport.interfaceInUseMessage)
        #expect(message(0xE000_02E2, usbAllowed: false) == USBTransport.sandboxMessage)
        let other = message(0xE000_02BE, usbAllowed: true)
        #expect(other.contains("USBInterfaceOpen") && other.contains("0xE00002BE"))
    }

    /// A busy or refused interface is an error at once: one attempt, nothing sent.
    @Test func aFailedOpenIsNotRetried() async {
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let transport = USBTransport(timeout: .seconds(1), settleDelay: .zero, backend: .ioUSBLib) {
            let pipes = IOUSBLibPipes(timeout: .seconds(1), openInterface: {
                attempts.withLock { $0 += 1 }
                throw IOUSBLibPipes.openError(kIOReturnExclusiveAccess, call: "USBInterfaceOpen", usbAllowed: true)
            }, reenumerate: { Issue.record("a failed open must not reset the scanner") })
            try await pipes.reclaim()
            return pipes
        }
        await #expect(throws: ScannerError.self) { try await transport.open() }
        #expect(attempts.withLock { $0 } == 1)
    }

    // MARK: Bulk transfers

    @Test func transfersPassTheirTimeoutAndData() async throws {
        let interface = FakeInterface { $0.reads = [(kIOReturnSuccess, Data([6]))] }
        let pipes = try await claimed(interface)
        try await pipes.write(Data([0x1C, 0x58]), timeout: nil)
        #expect(try await pipes.read(maxLength: 64, timeout: .milliseconds(300)) == Data([6]))
        #expect(interface.calls == [.write(Data([0x1C, 0x58]), 60_000), .read(64, 300)])
    }

    /// IOUSBLib reads 0 as "wait for ever".
    @Test func aTimeoutIsNeverZero() {
        #expect(IOUSBLibPipes.milliseconds(.zero) == 1)
        #expect(IOUSBLibPipes.milliseconds(.microseconds(10)) == 1)
        #expect(IOUSBLibPipes.milliseconds(.milliseconds(300)) == 300)
        #expect(IOUSBLibPipes.milliseconds(.seconds(1_000_000_000_000)) == .max)
    }

    @Test func errorCodesAreMapped() {
        func thrown(_ code: UInt32) -> (any Error)? {
            do { try IOUSBLibPipes.check(IOReturn(bitPattern: code), "ReadPipeTO"); return nil } catch { return error }
        }
        #expect(thrown(0) == nil)
        for code: UInt32 in [0xE000_02D6, 0xE000_4051] {
            guard case ScannerError.timedOut? = thrown(code) else { Issue.record("\(code) isn't a timeout"); continue }
        }
        for code: UInt32 in [0xE000_02E8, 0xE000_404F] { #expect(thrown(code) is USBStaleData) }
        for code: UInt32 in [0xE000_02C0, 0xE000_02D9, 0xE000_02D7, 0xE000_02EB, 0xE000_02ED, 0xE000_02CD, 0x1000_0003] {
            #expect(isDisconnect(thrown(code)), "\(String(code, radix: 16))")
        }
        #expect(thrown(0xE000_02C2)?.localizedDescription == "ReadPipeTO failed with 0xE00002C2.")
    }

    /// An overrun or a stall is cleared for the next read. A timeout isn't one: nothing was lost, and a scanner that is
    /// mid-scan takes only scan commands.
    @Test func onlyStaleDataClearsTheStall() async throws {
        let stalls: [IOReturn] = [kIOReturnOverrun, IOReturn(bitPattern: 0xE000_404F)]
        for code in stalls {
            let interface = FakeInterface { $0.reads = [(code, Data())] }
            let pipes = try await claimed(interface)
            await #expect(throws: USBStaleData.self) { try await pipes.read(maxLength: 64, timeout: nil) }
            #expect(interface.calls == [.read(64, 60_000), .clearStall])
        }
        let quiet = FakeInterface()
        let pipes = try await claimed(quiet)
        await #expect(throws: ScannerError.self) { try await pipes.read(maxLength: 64, timeout: nil) }
        #expect(quiet.calls == [.read(64, 60_000)])
    }

    // MARK: The Start button

    @Test func aPressEndsTheWaitWhileBulkTransfersRun() async throws {
        let interface = FakeInterface { $0.reads = [(kIOReturnSuccess, Data([6]))] }
        let pipes = try await claimed(interface)
        let ready = OSAllocatedUnfairLock(initialState: 0)
        let press = Task { try await pipes.readButton { ready.withLock { $0 += 1 } } }
        #expect(try await eventually { interface.isArmed })
        try await pipes.write(Data([0x1C]), timeout: nil)
        #expect(try await pipes.read(maxLength: 1, timeout: nil) == Data([6]))
        #expect(interface.isArmed)
        interface.complete(kIOReturnSuccess, Self.start)
        #expect(try await outcome(press).get() == Self.start)
        #expect(ready.withLock { $0 } == 1)
        #expect(!interface.calls.contains(.abort))
        // and the next press is a new read
        let second = Task { try await pipes.readButton {} }
        #expect(try await eventually { interface.isArmed })
        interface.complete(kIOReturnSuccess, Self.start)
        #expect(try await outcome(second).get() == Self.start)
    }

    @Test func cancellingEndsTheWaitAndKeepsTheInterface() async throws {
        let interface = FakeInterface { $0.reads = [(kIOReturnSuccess, Data([6]))] }
        let pipes = try await claimed(interface)
        let press = Task { try await pipes.readButton {} }
        #expect(try await eventually { interface.isArmed })
        press.cancel()
        await #expect(throws: CancellationError.self) { try await outcome(press).get() }
        #expect(interface.calls == [.arm, .abort])
        #expect(try await pipes.read(maxLength: 1, timeout: nil) == Data([6]))
    }

    @Test func aWaitCancelledBeforeItStartsArmsNothing() async throws {
        let interface = FakeInterface()
        let pipes = try await claimed(interface)
        let press = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await pipes.readButton { Issue.record("ready after a cancel") }
        }
        await #expect(throws: CancellationError.self) { try await outcome(press).get() }
        await pipes.release()
        #expect(interface.calls == [.close])
    }

    /// The callback must come before the interface is closed and freed.
    @Test func releaseEndsAWaitBeforeClosing() async throws {
        let interface = FakeInterface()
        let pipes = try await claimed(interface)
        let press = Task { try await pipes.readButton {} }
        #expect(try await eventually { interface.isArmed })
        await pipes.release()
        await #expect(throws: CancellationError.self) { try await outcome(press).get() }
        #expect(interface.calls == [.arm, .abort, .close])
        #expect(interface.state.withLock { $0.lateCompletions } == 0)
        await #expect(throws: ScannerError.self) { try await pipes.write(Data([1]), timeout: nil) }
        await pipes.release()
        #expect(interface.calls.filter { $0 == .close }.count == 1)
    }

    /// A callback that never comes doesn't keep the caller, or the release, waiting for ever.
    @Test func releaseGivesUpOnAReadThatNeverEnds() async throws {
        let interface = FakeInterface { $0.ignoresAbort = true }
        let pipes = try await claimed(interface, abortGrace: .milliseconds(20))
        let press = Task { try await pipes.readButton {} }
        #expect(try await eventually { interface.isArmed })
        await pipes.release()
        await #expect(throws: CancellationError.self) { try await outcome(press).get() }
        interface.complete(kIOReturnAborted)  // too late, and harmless
        #expect(try await eventually { interface.state.withLock { $0.lateCompletions } == 1 })
    }

    /// Nobody cancelled, so an aborted read means that the cable was pulled.
    @Test func anUnpluggedScannerEndsTheWaitWithADisconnect() async throws {
        let interface = FakeInterface()
        let pipes = try await claimed(interface)
        let press = Task { try await pipes.readButton {} }
        #expect(try await eventually { interface.isArmed })
        interface.complete(kIOReturnAborted)
        let error = await #expect(throws: ScannerError.self) { try await outcome(press).get() }
        #expect(isDisconnect(error))
    }

    @Test func aButtonReadThatCannotStartFails() async throws {
        let refused = FakeInterface { $0.armCode = kIOReturnNoDevice }
        let pipes = try await claimed(refused)
        let error = await #expect(throws: ScannerError.self) { try await pipes.readButton { Issue.record("not ready") } }
        #expect(isDisconnect(error))
        await pipes.release()
        #expect(refused.calls == [.arm, .close])  // nothing is pending, so nothing to abort

        let buttonless = FakeInterface(interruptPacketSize: 0)
        let other = try await claimed(buttonless)
        await #expect(throws: ScannerError.self) { try await other.readButton {} }
        #expect(buttonless.calls.isEmpty)
    }

    // MARK: Reset and the whole transport

    @Test func resetClosesTheInterfaceFirst() async throws {
        let interface = FakeInterface()
        let pipes = try await claimed(interface)
        try await pipes.resetDevice()
        #expect(interface.calls == [.close, .write(Data("reset".utf8), 0)])
    }

    /// The recovery rules live in ``USBTransport``, so this backend gets them: the check for an interrupted scan comes
    /// first, and header and parameters are separate transfers.
    @Test func theTransportChecksForAnInterruptedScanFirst() async throws {
        let ack = Data([6]), nak = Data([0x15])
        let interface = FakeInterface {
            $0.reads = [(kIOReturnTimeout, Data()), (kIOReturnSuccess, nak), (kIOReturnTimeout, Data()), (kIOReturnSuccess, ack)]
        }
        let transport = USBTransport(timeout: .seconds(1), settleDelay: .zero, backend: .ioUSBLib) { try await claimed(interface) }
        try await transport.open()
        #expect(try await transport.transfer([Data("head".utf8), Data("body".utf8)], replyLength: 1) == ack)
        let writes = interface.calls.compactMap { call -> Data? in
            if case .write(let data, _) = call { data } else { nil }
        }
        let expected: [String] = ["IMG x0000000", "head", "body"]
        #expect(writes.map { String(decoding: $0, as: UTF8.self) } == expected)
        await transport.close()
        #expect(interface.calls.last == .close)
    }

    // MARK: The run loop

    /// Completions arrive on the thread, and stopping waits for it to end, even straight after starting.
    @Test func runLoopThreadDeliversAndStops() async throws {
        final class Fired: Sendable { let count = OSAllocatedUnfairLock(initialState: 0) }
        let fired = Fired()
        var context = CFRunLoopSourceContext()
        context.info = Unmanaged.passUnretained(fired).toOpaque()
        context.perform = { info in
            guard let info else { return }
            Unmanaged<Fired>.fromOpaque(info).takeUnretainedValue().count.withLock { $0 += 1 }
        }
        let source = try #require(CFRunLoopSourceCreate(nil, 0, &context))
        let thread = RunLoopThread(source: source)
        CFRunLoopSourceSignal(source)
        thread.wakeUp()
        #expect(try await eventually { fired.count.withLock { $0 } == 1 })
        thread.stop()
        #expect(thread.isFinished)  // the interface is freed next

        let brief = RunLoopThread(source: try #require(CFRunLoopSourceCreate(nil, 0, &context)))
        brief.stop()
        #expect(brief.isFinished)
        withExtendedLifetime(fired) {}
    }
}
#endif

import Foundation
import Network
import os
import Testing
@testable import PhastPhotoProtocol
@testable import PhastPhotoWiFi

/// A Network.framework object that is cancelled before it starts may never tell its state handler, even if it is
/// cancelled again. Waiting for it to start must end all the same, whether the task was cancelled or its time ran out.
/// No sockets are used: nothing gets to start.
@Suite(.timeLimit(.minutes(1))) struct CancelledStartTests {
    private static let queue = DispatchQueue(label: "CancelledStartTests")

    /// Runs `start` in a task of its own, cancelled already unless told otherwise, and says how it ended; nil if it is
    /// still waiting.
    private func outcome(cancelled: Bool = true,
                         of start: @escaping @Sendable () async throws -> Void) async throws -> Result<Void, Error>? {
        let ended = OSAllocatedUnfairLock<Result<Void, Error>?>(initialState: nil)
        // Not awaited: a wait that never ends would take the test with it.
        Task {
            if cancelled { withUnsafeCurrentTask { $0?.cancel() } }
            do {
                try await start()
                ended.withLock { $0 = .success(()) }
            } catch {
                ended.withLock { $0 = .failure(error) }
            }
        }
        _ = try await eventually { ended.withLock { $0 != nil } }
        return ended.withLock { $0 }
    }

    /// The silent case is a cancel that the framework has dealt with before the start comes. Nothing says when that is:
    /// before a start, `state` stays at `.setup`. Too short a pause can't fail the test, only make it easier to pass.
    private static func letTheCancelFinish() async throws { try await Task.sleep(for: .milliseconds(300)) }

    private func expectCancelled(_ outcome: Result<Void, Error>?) {
        guard let outcome else {
            Issue.record("still waiting for a start that was cancelled")
            return
        }
        #expect(throws: CancellationError.self) { try outcome.get() }
    }

    private func expectClosed(_ outcome: Result<Void, Error>?) {
        guard let outcome else {
            Issue.record("still waiting for a start whose time is up")
            return
        }
        #expect { try outcome.get() } throws: { if case ScannerError.connectionClosed = $0 { true } else { false } }
    }

    @Test(arguments: [false, true]) func aConnectionCancelledBeforeItStarts(udp: Bool) async throws {
        let connection = NWConnection(host: "127.0.0.1", port: 9, using: udp ? .udp : .tcp)
        connection.cancel()
        try await Self.letTheCancelFinish()
        let limit = TimeLimit(connection, queue: Self.queue, after: .seconds(600))
        expectCancelled(try await outcome {
            try await NetworkTransport.start(connection, queue: Self.queue, limit: limit)
        })
    }

    @Test(arguments: [false, true]) func aConnectionWhoseTimeIsUpBeforeItStarts(udp: Bool) async throws {
        let connection = NWConnection(host: "127.0.0.1", port: 9, using: udp ? .udp : .tcp)
        let limit = TimeLimit(connection, queue: Self.queue, after: .seconds(600))
        limit.expire()
        try await Self.letTheCancelFinish()
        expectClosed(try await outcome(cancelled: false) {
            try await NetworkTransport.start(connection, queue: Self.queue, limit: limit)
        })
        #expect(limit.isOver)
    }

    /// The real timer, and the claim that opening a session starts its connection through.
    @Test func aClaimWhoseTimerFiresBeforeItStarts() async throws {
        let connection = NWConnection(host: "127.0.0.1", port: 9, using: .tcp)
        let limit = TimeLimit(connection, queue: Self.queue, after: .zero)
        #expect(try await eventually { limit.isOver })
        try await Self.letTheCancelFinish()
        expectClosed(try await outcome(cancelled: false) {
            try await NetworkTransport.start(connection, queue: Self.queue, limit: limit, claim: Claim(connection))
        })
    }

    /// The time runs out once the wait has begun, on a connection that says nothing about it.
    @Test func aWaitWhoseTimeRunsOut() async throws {
        let limit = TimeLimit(NWConnection(host: "127.0.0.1", port: 9, using: .tcp), queue: Self.queue, after: .seconds(600))
        expectClosed(try await outcome(cancelled: false) {
            try await StartWait.run { wait in
                #expect(limit.covers(wait))
                limit.expire()
            } onCancel: {
                Issue.record("nothing cancelled the task")
            }
        })
    }

    @Test func aTimeLimitThatWasStoppedDoesNothing() {
        let limit = TimeLimit(NWConnection(host: "127.0.0.1", port: 9, using: .tcp), queue: Self.queue, after: .seconds(600))
        limit.stop()
        limit.expire()
        #expect(!limit.isOver)
    }

    /// The task is cancelled inside the start closure, or once that has returned. The object never says a word.
    @Test(arguments: [false, true]) func aWaitCancelledOnceItHasBegun(whileStarting: Bool) async throws {
        let cancels = OSAllocatedUnfairLock(initialState: 0)
        expectCancelled(try await outcome(cancelled: false) {
            let started = OnceFlag()
            let waiting = Task {
                try await StartWait.run { _ in
                    if whileStarting { withUnsafeCurrentTask { $0?.cancel() } }
                    _ = started.claim()
                } onCancel: {
                    cancels.withLock { $0 += 1 }
                }
            }
            #expect(try await eventually { started.isClaimed })
            if !whileStarting { waiting.cancel() }
            try await waiting.value
        })
        #expect(cancels.withLock { $0 } == 1)
    }

    /// Cancelling the object can make it report its own end before the wait hears of the cancelled task.
    @Test func aCancelledTaskGetsACancellationErrorWhateverTheObjectSaysFirst() async throws {
        expectCancelled(try await outcome(cancelled: false) {
            let current = OSAllocatedUnfairLock<StartWait?>(initialState: nil)
            try await StartWait.run { wait in
                current.withLock { $0 = wait }
                withUnsafeCurrentTask { $0?.cancel() }
            } onCancel: {
                current.withLock { $0 }?.end(.failure(ScannerError.connectionClosed))
            }
        })
    }

    @Test func theFirstResultCounts() async throws {
        try await StartWait.run { wait in
            wait.end(.success(()))
            wait.end(.failure(ScannerError.connectionClosed))
        } onCancel: {}
    }

    @Test func aMulticastGroupCancelledBeforeItStarts() async throws {
        let address = NWEndpoint.hostPort(host: "239.255.255.250", port: 42999)
        let group = NWConnectionGroup(with: try NWMulticastGroup(for: [address]), using: .udp)
        group.setReceiveHandler { _, _, _ in }
        let (_, packets) = AsyncThrowingStream.makeStream(of: EpsonPushScan.Announcement.self)
        expectCancelled(try await outcome {
            try await WiFiScanButton.start(group, queue: Self.queue, announcements: packets)
        })
    }

    @Test func aListenerCancelledBeforeItStarts() async throws {
        let listener = try NWListener(using: .udp)
        listener.newConnectionHandler = { $0.cancel() }
        listener.cancel()
        try await Self.letTheCancelFinish()
        let (_, incoming) = AsyncThrowingStream.makeStream(of: NWConnection.self)
        expectCancelled(try await outcome {
            try await WiFiScanButton.start(listener, queue: Self.queue, incoming: incoming)
        })
    }
}

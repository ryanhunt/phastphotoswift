import Foundation
import Network
import os
import Testing
@testable import PhastPhotoProtocol
@testable import PhastPhotoWiFi

/// A Network.framework object that is cancelled before it starts may never tell its state handler, even if it is
/// cancelled again. Waiting for it to start must end all the same. No sockets are used: nothing gets to start.
@Suite(.timeLimit(.minutes(1))) struct CancelledStartTests {
    private static let queue = DispatchQueue(label: "CancelledStartTests")

    /// Runs `start` in a task that is cancelled already, and says how it ended; nil if it is still waiting.
    private func outcome(of start: @escaping @Sendable () async throws -> Void) async throws -> Result<Void, Error>? {
        let ended = OSAllocatedUnfairLock<Result<Void, Error>?>(initialState: nil)
        // Not awaited: a wait that never ends would take the test with it.
        Task {
            withUnsafeCurrentTask { $0?.cancel() }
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

    @Test(arguments: [false, true]) func aConnectionCancelledBeforeItStarts(udp: Bool) async throws {
        let connection = NWConnection(host: "127.0.0.1", port: 9, using: udp ? .udp : .tcp)
        connection.cancel()
        try await Self.letTheCancelFinish()
        expectCancelled(try await outcome { try await NetworkTransport.start(connection, queue: Self.queue) })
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

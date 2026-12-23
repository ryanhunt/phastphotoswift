import Foundation
import Network
@testable import PhastPhotoProtocol
import PhastPhotoTesting
import Testing
@testable import PhastPhotoWiFi

@Suite struct WiFiStartDiscoveryTests {
    @Test func unicastNeverConstructsAGroup() throws {
        let group = try WiFiScanButton.Discovery.unicastOnly.makeGroup {
            throw ScannerError.connectionClosed
        }
        #expect(group == nil)
        #if os(iOS)
        #expect(WiFiScanButton.Discovery.platformDefault == .unicastOnly)
        #endif
    }

    @Test func onlyTheLiveNetScanRowIndicatesDiscovery() throws {
        let oid: SNMPOID = "1.3.6.1.2.1.7.5.1.2.0.0.0.0.2968"
        #expect(WiFiScanButton.eventPortOID == oid)
        let row = SNMPBinding(oid: oid, value: .integer(2968))
        var response = SNMPPDU(kind: .getResponse, requestID: 1, errorStatus: 0, errorIndex: 0, bindings: [row])
        #expect(WiFiScanButton.isDiscovering(response))
        response.errorStatus = SNMPPDU.noSuchName
        #expect(!WiFiScanButton.isDiscovering(response))
        #expect(try WiFiScanButton.portOpen(response) == false)
        response.errorStatus = 0
        for rows in [[], [row, row], [SNMPBinding(oid: oid, value: .integer(161))],
                     [SNMPBinding(oid: oid, value: .counter32(2968))],
                     [SNMPBinding(oid: oid.appending(0), value: .integer(2968))]] {
            response.bindings = rows
            #expect(!WiFiScanButton.isDiscovering(response))
            #expect(throws: ScannerError.self) { try WiFiScanButton.portOpen(response) }
        }
    }

    @Test func freshReceiverRestartAndCounterWrap() {
        #expect(WiFiScanButton.transactions(after: nil) == Array(UInt16(1)...32))
        for last: UInt16 in [1, 18, 570, 65535] {
            let ids = WiFiScanButton.transactions(after: last)
            #expect(ids.first == last &+ 1)
            #expect(ids.contains(1))
            #expect(ids.contains(last &- 2)) // more offers in flight after the previous match
            #expect(ids.contains(last &+ 8)) // presses while the receiver was off
            #expect(ids.count <= 47)
            #expect(Set(ids).count == ids.count)
        }
    }

    @Test func retryRequiresANewPressAndAdvancesOnlyAfterACompleteWindow() {
        var window = WiFiScanButton.DiscoveryWindow()
        let first = window.begin(after: nil)
        #expect(first == Array(UInt16(1)...32))
        window.closed()
        let interrupted = window.begin(after: nil)
        #expect(interrupted == first)
        window.exhausted()
        let duplicate = window.begin(after: nil)
        #expect(duplicate.isEmpty)
        window.closed()
        let second = window.begin(after: nil)
        #expect(second == Array(UInt16(33)...64))
        #expect(WiFiScanButton.transactions(after: nil, startingAt: 65535).prefix(3) == [65535, 0, 1])
    }

    @Test func realAnnouncementTakesPriority() {
        var state = WiFiScanButton.DiscoveryState()
        #expect(!state.recent)
        let initial = state.offer(3)
        #expect(initial)
        #expect(state.recent)
        #expect(!state.hasMulticast)
        state.record(2345, multicast: true)
        #expect(state.hasMulticast)
        let late = state.offer(4)
        #expect(!late)
        #expect(state.transaction == 2345)
    }
}

@Suite(.timeLimit(.minutes(1)), .loopbackSockets)
struct WiFiScanButtonTests {
    @Test func manualTakeoverCancelsOutstandingUnicastPoll() async throws {
        let agent = try UDPAgent(table: [], mode: .silent)
        let port = try await agent.start()
        defer { agent.stop() }
        let client = SNMPClient(host: "127.0.0.1", port: port, community: "public", timeout: .seconds(5))
        let waiting = Task {
            try await client.exchange(.getRequest, oids: [WiFiScanButton.eventPortOID])
        }
        #expect(try await eventually { agent.received > 0 })
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        await client.close()
    }

    @Test(arguments: [false, true])
    func windowsButtonExchangeStartsOneScan(invalidRead: Bool) async throws {
        let queue = DispatchQueue(label: "WiFiScanButtonTests")
        let loopback = IPv4Address("127.0.0.1")!
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let (connections, incoming) = AsyncThrowingStream<NWConnection, Error>.makeStream()
        let (starts, start) = AsyncStream<Void>.makeStream()
        let (ends, end) = AsyncStream<Void>.makeStream()
        let scanner = SimulatedScanner()
        await scanner.load(prints: [.placeholder(), .placeholder(seed: 2), .placeholder(seed: 4)])
        let endpoint = try ISTestServer(scanner: scanner) { packet in
            let length = packet == FF680WJobControl.writeJob.request || invalidRead ? 0 : 8
            return ISPacket(type: packet.type.reply, payload: Data(count: length))
        }
        let jobPort = try await endpoint.start()
        defer { endpoint.stop() }
        let announced = OnceFlag()
        defer {
            incoming.finish()
            listener.cancel()
        }
        listener.newConnectionHandler = { incoming.yield($0) }
        try await WiFiScanButton.start(listener, queue: queue, incoming: incoming)
        let port = try #require(listener.port)
        let server = Task {
            defer { start.finish(); end.finish() }
            try await WiFiScanButton.serve(connections, queue: queue, start: start, end: end,
                                           announced: { announced.isClaimed }) { job in
                try await NetworkTransport(host: "127.0.0.1", port: jobPort, timeout: patience).perform(job)
            }
        }
        defer { server.cancel() }

        let unsolicited = try await request(.jobList, uid: 7, port: port, queue: queue)
        #expect(unsolicited.contains("<StatusOut>ERROR</StatusOut>"))
        _ = announced.claim()
        let earlyEnd = try await request(.end, uid: 9, port: port, queue: queue)
        #expect(earlyEnd.contains("<StatusOut>ERROR</StatusOut>"))
        let premature = try await request(.push, uid: 8, port: port, queue: queue)
        #expect(premature.contains("<StatusOut>ERROR</StatusOut>"))
        let list = try await request(.jobList, uid: 1, port: port, queue: queue)
        #expect(list.contains("<p:JobListResponse "))
        #expect(list.contains("Content-Length : 378\r\n"))
        #expect(list.contains("<CapabilityOut>PanelData=0110</CapabilityOut>"))
        let write: [ISPacket] = [FF680WJobControl.lock, FF680WJobControl.writeJob.request, .unlock()]
        #expect(endpoint.packets == write)
        let duplicateList = try await request(.jobList, uid: 1, port: port, queue: queue)
        #expect(duplicateList.contains("<StatusOut>ERROR</StatusOut>"))
        let wrong = try await request(.push, uid: 6, port: port, queue: queue, number: 1)
        #expect(wrong.contains("<StatusOut>ERROR</StatusOut>"))
        #expect(endpoint.packets == write)
        let push = try await request(.push, uid: 2, port: port, queue: queue)
        #expect(push.contains("<p:PushScanResponse "))
        let read: [ISPacket] = [FF680WJobControl.lock, FF680WJobControl.readJob.request, .unlock()]
        #expect(endpoint.packets == write + read)
        var iterator = starts.makeAsyncIterator()
        if invalidRead {
            #expect(push.contains("<StatusOut>ERROR</StatusOut>"))
            await #expect(throws: ScannerError.self) { try await server.value }
            #expect(await iterator.next() == nil)
            return
        }
        #expect(push.contains("Content-Length : 276\r\n"))
        try #require(push.contains("<StatusOut>OK</StatusOut>"))
        try #require(await iterator.next() != nil)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let spool = RawSpool(directory: folder, prefix: "document", mode: .both, frontSide: .a)
        let transport = NetworkTransport(host: "127.0.0.1", port: jobPort, timeout: patience)
        let summary = try await ScannerSession.withSession(transport: transport, requiredModel: "FF-680W") { session in
            try await session.scan(.documentDefaults) { page in _ = try spool.write(page) }
        }
        #expect(summary.pageCount == 6)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(files.count == 6)
        for number in 1...3 {
            #expect(files.contains("\(spool.stamp)_document_00\(number).jpg"))
            #expect(files.contains("\(spool.stamp)_document_00\(number)_back.jpg"))
        }
        #expect(endpoint.packets.dropFirst(6).first == .lock())
        #expect(endpoint.packets.last == .unlock())
        let duplicate = try await request(.push, uid: 2, port: port, queue: queue)
        #expect(duplicate.contains("<StatusOut>ERROR</StatusOut>"))
        let done = try await request(.end, uid: 3, port: port, queue: queue)
        #expect(done.contains("<p:ScanEndResponse "))
        #expect(done.contains("Content-Length : 274\r\n"))
        #expect(done.contains("x-uid : 3\r\n"))

        incoming.finish()
        try await server.value
        #expect(await iterator.next() == nil)
        var endings = ends.makeAsyncIterator()
        #expect(await endings.next() != nil)
        #expect(await endings.next() == nil)
        #expect(endpoint.packetTypes.filter { $0 == .lock }.count == 3)
        #expect(endpoint.packetTypes.filter { $0 == .unlock }.count == 3)
    }

    @Test func malformedJobRepliesUnlockAndFail() async throws {
        let step = FF680WJobControl.readJob
        for bad in [ISPacket(type: .data, payload: Data(count: 8)),
                    ISPacket(type: step.request.type.reply, payload: Data(count: 7)),
                    ISPacket(type: step.request.type.reply, payload: Data(count: 9))] {
            let server = try ISTestServer(scanner: SimulatedScanner()) { _ in bad }
            let port = try await server.start()
            defer { server.stop() }
            let transport = NetworkTransport(host: "127.0.0.1", port: port, timeout: patience)
            await #expect(throws: ScannerError.self) { try await transport.perform(step) }
            #expect(server.packets == [FF680WJobControl.lock, step.request, .unlock()])
        }
    }

    @Test func refusedLockAndInvalidUnlock() async throws {
        for refused in [true, false] {
            let server = try ISTestServer(scanner: SimulatedScanner(), refusesLock: refused,
                                          unlockReply: ISPacket(type: .hello)) { packet in
                ISPacket(type: packet.type.reply)
            }
            let port = try await server.start()
            defer { server.stop() }
            let transport = NetworkTransport(host: "127.0.0.1", port: port, timeout: patience)
            await #expect(throws: ScannerError.self) { try await transport.perform(.writeJob) }
            #expect(server.packetTypes == (refused ? [.lock] : [.lock, FF680WJobControl.writeJob.request.type, .unlock]))
        }
    }

    @Test func cancellationDuringJobStillUnlocks() async throws {
        let (gate, resume) = AsyncStream<Void>.makeStream()
        let server = try ISTestServer(scanner: SimulatedScanner()) { packet in
            for await _ in gate { break }
            return ISPacket(type: packet.type.reply)
        }
        let port = try await server.start()
        defer { resume.finish(); server.stop() }
        let transport = NetworkTransport(host: "127.0.0.1", port: port, timeout: patience)
        let task = Task { try await transport.perform(.writeJob) }
        try #require(await eventually { server.packets.count == 2 })
        task.cancel()
        resume.yield(())
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(server.packets.last == .unlock())
    }

    @Test func onlyRedundantUDPRefusalsAreTolerated() async throws {
        var sent = 0
        try await WiFiScanButton.sendBurst(interval: .zero) { sent += 1 }
        #expect(sent == 3)
        sent = 0
        try await WiFiScanButton.sendBurst(interval: .zero) {
            sent += 1
            if sent == 2 { throw NWError.posix(.ECONNREFUSED) }
        }
        #expect(sent == 2)
        await #expect(throws: NWError.self) {
            try await WiFiScanButton.sendBurst(interval: .zero) { throw NWError.posix(.ECONNREFUSED) }
        }
        await #expect(throws: CancellationError.self) {
            try await WiFiScanButton.sendBurst(interval: .zero) { throw CancellationError() }
        }
    }

    @Test func missingScanEndAndCancellation() async throws {
        let (ends, end) = AsyncStream<Void>.makeStream()
        defer { end.finish() }
        try await WiFiScanButton.waitForEnd(ends, timeout: .zero)
        let (waiting, finish) = AsyncStream<Void>.makeStream()
        defer { finish.finish() }
        let task = Task { try await WiFiScanButton.waitForEnd(waiting) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    private func request(_ kind: EpsonPushScan.Request.Kind, uid: Int, port: NWEndpoint.Port,
                         queue: DispatchQueue, number: Int = 0) async throws -> String {
        let fields: String
        switch kind {
        case .jobList: fields = "<CapabilityIn>OfficeFormat</CapabilityIn><CapabilityIn>PanelData=0110</CapabilityIn>"
        case .push: fields = "<JobNumberIn>\(number)</JobNumberIn>"
        case .end: fields = ""
        }
        let soap = Data("""
            <s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope"><s:Body>
            <p:\(kind.rawValue) xmlns:p="http://schema.epson.net/EpsonNet/Scan/2004/pushscan">
            <ProductNameIn>PID 016B</ProductNameIn><IPAddressIn>C000020A</IPAddressIn><MACAddressIn>020000000001</MACAddressIn>
            \(fields)</p:\(kind.rawValue)></s:Body></s:Envelope>
            """.utf8)
        let head = "POST /PushScan HTTP/1.0\r\nContent-Length: \(soap.count)\r\nx-protocol-version: 3.00\r\nx-uid: \(uid)"
        let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        let timeout = DispatchWorkItem { connection.cancel() }
        queue.asyncAfter(deadline: .now() + 5, execute: timeout)
        defer { timeout.cancel(); connection.cancel() }
        let limit = TimeLimit(connection, queue: queue, after: .seconds(10))
        defer { limit.stop() }
        try await NetworkTransport.start(connection, queue: queue, limit: limit)
        // Split the header terminator across writes and coalesce its tail with the start of the body.
        for fragment in [Data((head + "\r\n\r").utf8), Data([10]) + soap.prefix(11), Data(soap.dropFirst(11))] {
            try await withCheckedThrowingContinuation { (sent: CheckedContinuation<Void, Error>) in
                connection.send(content: fragment, completion: .contentProcessed { error in
                    if let error { sent.resume(throwing: error) } else { sent.resume() }
                })
            }
        }
        var reply = Data()
        var finished = false
        while !finished {
            let (data, complete) = try await withCheckedThrowingContinuation {
                (read: CheckedContinuation<(Data, Bool), Error>) in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { data, _, done, error in
                    if let error { read.resume(throwing: error) } else { read.resume(returning: (data ?? Data(), done)) }
                }
            }
            reply.append(data)
            finished = complete
            if let split = reply.range(of: EpsonPushScan.Headers.separator) {
                let header = String(decoding: reply[..<split.lowerBound], as: UTF8.self)
                let length = try #require(header.components(separatedBy: "\r\n")
                    .first { $0.hasPrefix("Content-Length : ") }.flatMap { Int($0.dropFirst(17)) })
                if reply.count == split.upperBound + length { finished = true }
            }
        }
        return String(decoding: reply, as: UTF8.self)
    }
}

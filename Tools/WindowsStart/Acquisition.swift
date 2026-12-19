import Foundation
import PhastPhotoProtocol
import PhastPhotoScanner
import CStartSockets

private actor WindowsTransport: ScannerTransport {
    nonisolated let pollInterval: Duration = .milliseconds(30)
    private var connected = false

    private func read(_ count: Int) throws -> Data {
        guard count <= 16 * 1024 * 1024 else { throw Failure.invalidReply }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) in
            var offset = 0
            while offset < count {
                let n = scan_receive(p.bindMemory(to: UInt8.self).baseAddress! + offset, Int32(count - offset))
                guard n > 0 else { throw ScannerError.connectionClosed }
                offset += Int(n)
            }
        }
        return data
    }

    private func receive() throws -> ISPacket {
        let (type, count) = try ISPacket.parseHeader(read(ISPacket.headerLength))
        return ISPacket(type: type, payload: try read(count))
    }

    private func request(_ packet: ISPacket) throws -> Data {
        guard connected else { throw ScannerError.notConnected }
        do {
            try packet.encoded.withUnsafeBytes { p in
                var offset = 0
                while offset < p.count {
                    let n = scan_write(p.bindMemory(to: UInt8.self).baseAddress! + offset, Int32(p.count - offset))
                    guard n > 0 else { throw ScannerError.connectionClosed }
                    offset += Int(n)
                }
            }
            let reply = try receive()
            guard reply.type == packet.type.reply else { throw ScannerError.unexpectedPacket(type: reply.type.rawValue) }
            return reply.payload
        } catch {
            connected = false
            scan_disconnect()
            throw error
        }
    }

    func open() throws { try claim(.lock()) }

    private func claim(_ lock: ISPacket) throws {
        let code = scan_connect()
        guard code == 0 else { throw ScannerError.connectionFailed("Winsock \(code)") }
        connected = true
        do {
            let hello = try receive()
            guard hello.type == .hello else { throw Failure.invalidReply }
            guard try request(lock) == Data([ESCI2.acknowledge]) else { throw ScannerError.busy(holder: nil) }
            log("TCP 1865 locked")
        } catch {
            scan_disconnect()
            connected = false
            throw error
        }
    }

    func prepare(write: Bool) throws {
        let step: FF680WJobControl = write ? .writeJob : .readJob
        try claim(FF680WJobControl.lock)
        defer { close() }
        let result = try request(step.request)
        guard result.count == step.replyLength else { throw Failure.invalidReply }
        log("\(write ? "JOBW" : "JOBR") accepted, \(result.count) bytes")
    }

    func transfer(_ chunks: [Data], replyLength: Int) throws -> Data {
        let bytes = chunks.reduce(into: Data()) { $0.append($1) }
        if bytes.count >= 12 { log("ESC/I-2 \(String(decoding: bytes.prefix(4), as: UTF8.self))") }
        return try request(.data(bytes, replyLength: replyLength))
    }

    func close() {
        guard connected else { return }
        do { _ = try request(.unlock()); log("TCP 1865 unlocked") }
        catch { log("Unlock unconfirmed") }
        scan_disconnect()
        connected = false
    }
}

func prepareButtonJob(write: Bool) async throws {
    try await WindowsTransport().prepare(write: write)
}

func acquire(checkOnly: Bool) async throws {
    try await ScannerSession.withSession(transport: WindowsTransport(), requiredModel: "FF-680W") { session in
        let status = try await session.status()
        guard status.isReady else { throw ScannerError.notReady(status) }
        log("Scanner ready")
        if checkOnly { return }
        guard let local = ProcessInfo.processInfo.environment["LOCALAPPDATA"] else { throw Failure.verification }
        let dir = URL(fileURLWithPath: local).appendingPathComponent("PhastPhoto/StartTests")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("start-\(UUID().uuidString).jpg")
        let summary = try await session.scan(ScanSettings(resolution: 300, duplex: false)) { page in
            _ = await session.stopAfterCurrentPrint()
            try page.jpeg.write(to: file, options: .withoutOverwriting)
            log("Saved \(file.lastPathComponent) \(page.width)x\(page.height), \(page.jpeg.count) bytes")
        }
        guard summary.pageCount == 1 else { throw Failure.invalidJob }
        log("Scan complete: \(summary.pageCount) page(s)")
    }
}

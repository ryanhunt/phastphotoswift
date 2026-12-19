import Foundation
import Dispatch
import PhastPhotoProtocol
import CStartSockets

func log(_ text: String) {
    FileHandle.standardOutput.write(Data("\(Date()) \(text)\n".utf8))
}
enum Failure: Error { case timeout, invalidReply, verification, socket, invalidJob }

func exchange(_ name: [UInt8]? = nil) throws -> [UInt8] {
    let id = Int32.random(in: 1...100000)
    let request = name.map { WindowsPairing.setRequest($0, id: id) } ??
        SNMP.request(.getRequest, requestID: id, community: SNMP.defaultPairingCommunity, oids: [WindowsPairing.oid])
    var response = [UInt8](repeating: 0, count: 4096)
    let n = start_exchange(Array(request), Int32(request.count), &response, 4096)
    guard n > 0 else { throw Failure.timeout }
    let (community, pdu) = try SNMP.decode(Data(response.prefix(Int(n))))
    guard community == SNMP.defaultPairingCommunity, pdu.kind == .getResponse,
          pdu.requestID == id, pdu.errorStatus == 0, pdu.errorIndex == 0,
          pdu.bindings.count == 1, pdu.bindings[0].oid == WindowsPairing.oid,
          case .octets(let bytes) = pdu.bindings[0].value else { throw Failure.invalidReply }
    return bytes
}

func send(_ bytes: [UInt8], _ channel: Int32) throws {
    guard start_send(channel, bytes, Int32(bytes.count)) == bytes.count else { throw Failure.socket }
}

func announcementReply(_ request: [UInt8], host: String, ip: String) -> [UInt8]? {
    guard request.count == 102, request.prefix(5) == [2,6,0,0,102],
          request[12...19] == [0,2,101,110,0,0,0,28],
          request[20..<48].elementsEqual("service:NetScanMonitor-agent".utf8),
          request[48...49] == [0,8], request[50..<58].elementsEqual("PID 016B".utf8),
          request[58...59] == [0,40],
          request[60..<100].elementsEqual("Ver,ClientName,IPAddress,EventPort,Group".utf8),
          request.suffix(2) == [0,0] else { return nil }
    let attrs = Array("(Ver=3.0),(ClientName=\(host)),(IPAddress=\(ip)),(EventPort=2968),(Group=0)".utf8)
    let header: [UInt8] = [2,7,0,0,UInt8(21+attrs.count),0,0,0,0,0,request[10],request[11],
                           0,2,101,110,0,0,0,UInt8(attrs.count)]
    return header + attrs + [0]
}

let namespace = "http://schema.epson.net/EpsonNet/Scan/2004/pushscan"
let crlf = "\r\n"

func job() throws -> (String, String) {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    let deadline = Date().addingTimeInterval(5)
    while data.count < 32768 && Date() < deadline {
        let n = start_read(2, &buffer, 4096)
        guard n > 0 else { throw Failure.timeout }
        data.append(contentsOf: buffer.prefix(Int(n)))
        guard let boundary = data.range(of: Data("\r\n\r\n".utf8)) else { continue }
        let lines = String(decoding: data[..<boundary.lowerBound], as: UTF8.self).components(separatedBy: crlf)
        func field(_ key: String) -> String? {
            let matches = lines.filter { $0.lowercased().hasPrefix(key + ":") }
            guard matches.count == 1 else { return nil }
            return matches[0].dropFirst(key.count + 1).trimmingCharacters(in: .whitespaces)
        }
        guard lines.first == "POST /PushScan HTTP/1.0", let size = Int(field("content-length") ?? ""),
              (1...24576).contains(size), let uid = field("x-uid"), UInt32(uid) != nil else { throw Failure.invalidJob }
        let body = data[boundary.upperBound...]
        if body.count < size { continue }
        let xml = String(decoding: body, as: UTF8.self)
        // This probe recognizes only the captured FF-680W request dialect.
        guard body.count == size, xml.contains("<ProductNameIn>PID 016B</ProductNameIn>"),
              let operation = ["JobList","PushScan","ScanEnd"].first(where: {
                  xml.contains("<s:Body><p:\($0) xmlns:p=\"\(namespace)\">") && xml.contains("</p:\($0)></s:Body>")
              }) else { throw Failure.invalidJob }
        return (operation, uid)
    }
    throw Failure.invalidJob
}

func response(_ operation: String, _ uid: String) -> [UInt8] {
    var lines = ["<?xml version=\"1.0\" ?>", "<s:Envelope xmlns:s=\"http://www.w3.org/2003/05/soap-envelope\">",
                 "  <s:Body>", "    <p:\(operation)Response xmlns:p=\"\(namespace)\">", "      <StatusOut>OK</StatusOut>"]
    if operation == "JobList" {
        lines += ["      <CapabilityOut>OfficeFormat</CapabilityOut>", "      <CapabilityOut>PanelData=0110</CapabilityOut>"]
    }
    lines += ["    </p:\(operation)Response>", "  </s:Body>", "</s:Envelope>", ""]
    let body = lines.joined(separator: crlf)
    let headers = ["HTTP/1.0 200 OK", "Server : Epson Net Scan Monitor/2.0", "Content-Type : application/octet-stream",
                   "Content-Length : \(body.utf8.count)", "x-protocol-name : Epson Network Service Protocol",
                   "x-protocol-version : 3.00", "x-uid : \(uid)", "x-status : 0001", "", ""]
    return Array((headers.joined(separator: crlf) + body).utf8)
}

func listenForStart(_ host: String, _ ip: String, scanOnce: Bool) async throws {
    let work = DispatchGroup()
    defer { work.wait() }
    if scanOnce {
        try await acquire(checkOnly: true)
    }
    log(scanOnce ? "READY. JobList then PushScan will trigger one simplex scan." : "READY. Button events only.")
    let end = Date().addingTimeInterval(600)
    var triggered = false
    var prepared = false
    var finishedAt: Date?
    var last = Date.distantPast
    var reply = [UInt8]()
    var sent = 0
    var active: Date?
    while Date() < end {
        if triggered && work.wait(timeout: .now()) == .success {
            if let finishedAt {
                if Date().timeIntervalSince(finishedAt) > 65 { return }
            } else { finishedAt = Date() }
        }
        if sent < 3 && !reply.isEmpty && Date().timeIntervalSince(last) >= Double(sent) * 0.5 {
            try send(reply, 1)
            sent += 1
            log("UDP reply \(sent)")
        }
        let channel = start_poll(25)
        if channel < 0 { throw Failure.socket }
        if channel == 1 {
            var bytes = [UInt8](repeating: 0, count: 2048)
            let n = start_read(1, &bytes, 2048)
            guard n > 0 else { continue }
            log("UDP from scanner: \(n) bytes")
            guard let next = announcementReply(Array(bytes.prefix(Int(n))), host: host, ip: ip) else {
                log("Unexpected announcement")
                continue
            }
            if next != reply || Date().timeIntervalSince(last) > 2 {
                last = Date()
                reply = next
                sent = 0
            }
        } else if channel == 2 {
            defer { start_finish() }
            log("TCP accepted")
            do {
                let (op, uid) = try job()
                // FastFoto leaves the connection open until the scanner sends FIN.
                // Closing immediately can put the response and FIN in one segment.
                if scanOnce && op != "ScanEnd" {
                    guard !triggered, Date().timeIntervalSince(last) < 30 else { throw Failure.invalidJob }
                    if op == "JobList" {
                        try await prepareButtonJob(write: true)
                        prepared = true
                    } else {
                        guard prepared else { throw Failure.invalidJob }
                        try await prepareButtonJob(write: false)
                    }
                } else {
                    try await Task.sleep(for: .milliseconds(500))
                }
                try send(response(op, uid), 2)
                log("\(op) OK")
                if scanOnce && !triggered && op == "PushScan" {
                    triggered = true
                    work.enter()
                    Task.detached {
                        defer { work.leave() }
                        log("PushScan triggered TCP 1865 scan")
                        do { try await acquire(checkOnly: false) }
                        catch { log("Scan failed: \(error.localizedDescription)") }
                    }
                }
                if op == "PushScan", Date().timeIntervalSince(active ?? .distantPast) > 60 {
                    active = Date()
                    log("Button event: \(ScanButtonEvent.start)")
                }
                if op == "ScanEnd" { active = nil }
                var trailing = [UInt8](repeating: 0, count: 1)
                let end = start_read(2, &trailing, 1)
                log(end == 0 ? "Scanner closed TCP" : "No clean scanner close")
            } catch { log("Job failed: \(error)") }
        }
    }
}

func run() async throws {
    let args = CommandLine.arguments
    guard args.count == 4, ["check","pair","listen","scan-once"].contains(args[1]) else {
        log("WindowsStart check|pair|listen|scan-once <local IPv4> <scanner IPv4>")
        exit(2)
    }
    let host = "PhastPhotoWin01"
    let name = Array(host.utf8)
    let err = start_open(args[2], args[3])
    guard err == 0 else { log("Winsock error \(err)"); throw Failure.socket }
    let old = try exchange()
    log("Sockets ready. Current pairing has \(old.count) bytes. Matches receiver: \(old == name)")
    if args[1] == "check" { return }
    if old != name {
        guard args[1] == "pair", let local = ProcessInfo.processInfo.environment["LOCALAPPDATA"] else {
            throw Failure.verification
        }
        let dir = URL(fileURLWithPath: local).appendingPathComponent("PhastPhoto/WiFiStartCapture")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(old).write(to: dir.appendingPathComponent("previous-\(UUID().uuidString).bin"), options: .withoutOverwriting)
        log("Saved previous pairing privately")
        guard try exchange(name) == name else { throw Failure.verification }
        log("SET confirmed")
    }
    guard try exchange() == name else { throw Failure.verification }
    log("Independent GET verified receiver")
    try await listenForStart(host, args[2], scanOnce: args[1] == "scan-once")
}

do { try await run() } catch { log("Stopped: \(error)"); exit(1) }

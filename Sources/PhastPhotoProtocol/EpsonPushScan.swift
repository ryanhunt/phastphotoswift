import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

// FF-680W NetScanMonitor wire formats. See docs/PROTOCOL.md for capture provenance.
package enum EpsonPushScan {
    package static let port: UInt16 = 2968
    package static let multicastAddress = "239.255.255.253"
    package static let pid = "PID 016B"

    package struct Announcement: Sendable {
        private static let knownTags = ["Ver", "ClientName", "IPAddress", "EventPort", "Group"]
        package let transactionID: UInt16
        package let tags: [String]
        private let language: Data

        /// FF-680W v3 fields when the UDP listener is visible via SNMP but the multicast is lost.
        package init(transactionID: UInt16) {
            self.transactionID = transactionID
            tags = Self.knownTags
            language = Data("en".utf8)
        }

        package init?(_ data: Data) {
            let bytes = [UInt8](data)
            guard bytes.count >= 14, bytes[0] == 2, bytes[1] == 6,
                  bytes[2...4].reduce(0, { ($0 << 8) | Int($1) }) == bytes.count,
                  bytes[7...9].allSatisfy({ $0 == 0 }) else { return nil }
            transactionID = UInt16(bytes[10]) << 8 | UInt16(bytes[11])
            var offset = 12
            func readField() -> ArraySlice<UInt8>? {
                guard bytes.count - offset >= 2 else { return nil }
                let length = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
                offset += 2
                guard length <= bytes.count - offset else { return nil }
                let field = bytes[offset..<(offset + length)]
                offset += length
                return field
            }
            guard let language = readField(), !language.isEmpty, readField() != nil,
                  let service = readField(), service.elementsEqual("service:NetScanMonitor-agent".utf8),
                  let product = readField(), product.elementsEqual(EpsonPushScan.pid.utf8),
                  let attributes = readField(), readField() != nil, offset == bytes.count,
                  let fields = String(bytes: attributes, encoding: .ascii) else { return nil }
            self.language = Data(language)
            let requested = fields.components(separatedBy: ",")
            var seen = Set<String>()
            tags = requested.contains("Ver")
                ? requested.filter { Self.knownTags.contains($0) && seen.insert($0).inserted }
                : Self.knownTags
        }

        package func reply(clientName: String, address: String) -> Data? {
            let values = ["Ver": "3.0", "ClientName": clientName, "IPAddress": address,
                          "EventPort": String(EpsonPushScan.port), "Group": "0"]
            let fields = tags.compactMap { key in values[key].map { "(\(key)=\($0))" } }
            let text = Data(fields.joined(separator: ",").utf8)
            let length = 19 + language.count + text.count
            guard length <= 65_507 else { return nil }  // IPv4 UDP payload limit
            var packet = Data([2, 7, 0, UInt8(truncatingIfNeeded: length >> 8), UInt8(truncatingIfNeeded: length),
                               0, 0, 0, 0, 0])
            packet.appendBigEndian(transactionID)
            packet.appendBigEndian(UInt16(language.count))
            packet.append(language)
            packet.appendBigEndian(UInt16(0))  // error code
            packet.appendBigEndian(UInt16(text.count))
            packet.append(text)
            packet.append(0)  // authentication-block count
            return packet
        }
    }

    package struct Headers: Sendable {
        package static let limit = 4096
        static let bodyLimit = 8192
        package static let separator = Data([13, 10, 13, 10])
        package let length: Int
        private let uid: String
        let version: String

        package init?(_ data: Data) {
            guard data.count <= Self.limit, let text = String(data: data, encoding: .ascii) else { return nil }
            let lines = text.components(separatedBy: "\r\n")
            guard lines.first == "POST /PushScan HTTP/1.0" || lines.first == "POST /PushScan HTTP/1.1" else { return nil }
            var fields: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { return nil }
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                guard fields.updateValue(value, forKey: key) == nil else { return nil }
            }
            guard fields["transfer-encoding"] == nil, let size = fields["content-length"], let length = Int(size),
                  (1...Self.bodyLimit).contains(length), let uid = fields["x-uid"], !uid.isEmpty, uid.utf8.count <= 64,
                  uid.utf8.allSatisfy({ (33...126).contains($0) }),
                  let version = fields["x-protocol-version"], ["2.00", "3.00"].contains(version) else { return nil }
            self.length = length
            self.uid = uid
            self.version = version
        }

        package func response(to request: Request, ok: Bool) -> Data {
            let element = request.kind.rawValue + "Response"
            let capabilities = ok && request.kind == .jobList ? request.capabilities : []
            let bodyLines = ["<?xml version=\"1.0\" ?>", "<s:Envelope xmlns:s=\"\(Request.soapNamespace)\">",
                             "  <s:Body>", "    <p:\(element) xmlns:p=\"\(Request.namespace)\">",
                             "      <StatusOut>\(ok ? "OK" : "ERROR")</StatusOut>"]
                + capabilities.map { "      <CapabilityOut>\(Self.escape($0))</CapabilityOut>" }
                + ["    </p:\(element)>", "  </s:Body>", "</s:Envelope>", ""]
            let body = bodyLines.joined(separator: "\r\n")
            let fields = ["HTTP/1.0 200 OK", "Server : Epson Net Scan Monitor/2.0",
                          "Content-Type : application/octet-stream", "Content-Length : \(body.utf8.count)",
                          "x-protocol-name : Epson Network Service Protocol", "x-protocol-version : \(version)",
                          "x-uid : \(uid)", "x-status : 0001", "", ""]
            return Data((fields.joined(separator: "\r\n") + body).utf8)
        }

        private static func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
        }
    }

    package struct Request: Sendable {
        fileprivate static let namespace = "http://schema.epson.net/EpsonNet/Scan/2004/pushscan"
        fileprivate static let soapNamespace = "http://www.w3.org/2003/05/soap-envelope"
        package enum Kind: String, Sendable { case jobList = "JobList", push = "PushScan", end = "ScanEnd" }
        package let kind: Kind
        package let product: String?
        package let jobNumber: UInt32?
        package let capabilities: [String]

        package init?(body: Data) {
            guard let text = String(data: body, encoding: .utf8),
                  text.range(of: "<!DOCTYPE", options: .caseInsensitive) == nil else { return nil }
            let delegate = RequestXML()
            let parser = XMLParser(data: body)
            parser.shouldProcessNamespaces = true
            parser.shouldResolveExternalEntities = false
            parser.delegate = delegate
            guard parser.parse(), let kind = delegate.kind else { return nil }
            self.kind = kind
            product = delegate.product
            jobNumber = delegate.jobNumber
            capabilities = delegate.capabilities
        }
    }

    private final class RequestXML: NSObject, XMLParserDelegate {
        var kind: Request.Kind?
        var product: String?
        var jobNumber: UInt32?
        var capabilities: [String] = []
        private var depth = 0
        private var actionDepth: Int?
        private var field = ""

        private var inBody = false

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            depth += 1
            if depth == 1, name != "Envelope" || namespaceURI != Request.soapNamespace { parser.abortParsing(); return }
            if depth == 2 { inBody = name == "Body" && namespaceURI == Request.soapNamespace }
            if depth == 3, inBody, namespaceURI == Request.namespace, let operation = Request.Kind(rawValue: name) {
                guard kind == nil else { parser.abortParsing(); return }
                kind = operation
                actionDepth = depth
            }
            if let actionDepth, depth > actionDepth {
                // The operation's fields are scalar. Never concatenate text around a nested element.
                guard depth == actionDepth + 1 else { parser.abortParsing(); return }
                field = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if depth == actionDepth.map({ $0 + 1 }) { field += string }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            if depth == actionDepth.map({ $0 + 1 }) {
                switch name {
                case "ProductNameIn":
                    guard product == nil else { parser.abortParsing(); return }
                    product = field.trimmingCharacters(in: .whitespacesAndNewlines)
                case "JobNumberIn":
                    let value = field.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard kind == .push, jobNumber == nil, value.utf8.allSatisfy({ (48...57).contains($0) }),
                          let number = UInt32(value) else { parser.abortParsing(); return }
                    jobNumber = number
                case "CapabilityIn": capabilities.append(field)
                default: break
                }
            }
            if depth == actionDepth { actionDepth = nil }
            depth -= 1
        }
    }
}

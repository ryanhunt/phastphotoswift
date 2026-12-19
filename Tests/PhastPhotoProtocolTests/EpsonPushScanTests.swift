import Foundation
import Testing
@testable import PhastPhotoProtocol

@Suite struct EpsonPushScanTests {
    private func announcement(tags: String) -> Data {
        var data = Data([2, 6, 0, 0, 0, 0x20, 0, 0, 0, 0, 0x12, 91])
        for field in ["en", "", "service:NetScanMonitor-agent", "PID 016B", tags, ""] {
            data.appendBigEndian(UInt16(field.utf8.count))
            data.append(contentsOf: field.utf8)
        }
        data[4] = UInt8(data.count)
        return data
    }

    @Test func announcementReplyUsesRequestedOrderAndTransactionID() throws {
        let announcement = announcement(tags: "Ver,EventPort,NewTag,ClientName,IPAddress,Group,EventPort")
        let packet = try #require(EpsonPushScan.Announcement(announcement))
        let response = try #require(packet.reply(clientName: "Already Paired.", address: "192.0.2.10"))
        let fields = "(Ver=3.0),(EventPort=2968),(ClientName=Already Paired.),(IPAddress=192.0.2.10),(Group=0)"
        #expect(response.prefix(2) == Data([2, 7]))
        #expect(Int(response[4]) == response.count)
        #expect(response[11] == 91)
        #expect(response[10] == 0x12)
        #expect(response[13] == 2)
        #expect(Int(response[19]) == fields.utf8.count)
        #expect(response.dropFirst(20) == Data(fields.utf8) + Data([0]))
        for length in 0..<announcement.count {
            #expect(EpsonPushScan.Announcement(announcement.prefix(length)) == nil)
        }
        var truncatedField = announcement.dropLast(2)
        truncatedField[4] = UInt8(truncatedField.count)
        #expect(EpsonPushScan.Announcement(truncatedField) == nil)
    }

    @Test func windowsAnnouncementAndReplyLengths() throws {
        let capturedShape = announcement(tags: "Ver,ClientName,IPAddress,EventPort,Group")
        #expect(capturedShape.count == 102)
        let packet = try #require(EpsonPushScan.Announcement(capturedShape))
        let reply = try #require(packet.reply(clientName: "PhotoReceiver01", address: "192.0.2.123"))
        let fallback = EpsonPushScan.Announcement(transactionID: packet.transactionID)
        #expect(fallback.reply(clientName: "PhotoReceiver01", address: "192.0.2.123") == reply)
        #expect(reply.count == 110)
        #expect(reply[19] == 89)
        let long = try #require(packet.reply(clientName: String(repeating: "a", count: 250), address: "192.0.2.3"))
        #expect(Int(long[3]) * 256 + Int(long[4]) == long.count)
        #expect(Int(long[18]) * 256 + Int(long[19]) == long.count - 21)
    }

    @Test func jobControlUsesTheSeparatePacketType() {
        let list = FF680WJobControl.writeJob.request
        let read = FF680WJobControl.readJob.request
        #expect(list.type.rawValue == 0x2300)
        #expect(list.payload.prefix(12) == Data([0, 0, 0, 50, 0, 0, 0, 0]) + Data("JOBW".utf8))
        #expect(list.payload.count == 58)
        #expect(read.type.reply.rawValue == 0xa300)
        #expect(read.payload == Data([0, 0, 0, 4, 0, 0, 0, 8]) + Data("JOBR".utf8))
    }

    @Test func jobListCapabilitiesAndRequestHeadersAreEchoed() throws {
        let body = Data("""
            <s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope"><s:Body>
            <p:JobList xmlns:p="http://schema.epson.net/EpsonNet/Scan/2004/pushscan">
            <ProductNameIn>PID 016B</ProductNameIn><p:CapabilityIn>Paper&amp;Photo</p:CapabilityIn>
            </p:JobList></s:Body></s:Envelope>
            """.utf8)
        let header = Data("POST /PushScan HTTP/1.0\r\nContent-Length : \(body.count)\r\nx-uid : 123\r\nx-protocol-version : 3.00".utf8)
        let headers = try #require(EpsonPushScan.Headers(header))
        let request = try #require(EpsonPushScan.Request(body: body))
        #expect(request.kind == .jobList)
        #expect(request.product == EpsonPushScan.pid)
        #expect(request.capabilities == ["Paper&Photo"])
        let response = headers.response(to: request, ok: true)
        let split = try #require(response.range(of: EpsonPushScan.Headers.separator))
        let responseHeaders = String(decoding: response[..<split.lowerBound], as: UTF8.self)
        let responseBody = String(decoding: response[split.upperBound...], as: UTF8.self)
        #expect(responseHeaders.contains("Content-Length : \(responseBody.utf8.count)\r\n"))
        #expect(responseHeaders.contains("x-uid : 123"))
        #expect(responseHeaders.contains("x-protocol-version : 3.00"))
        #expect(responseBody.contains("<CapabilityOut>Paper&amp;Photo</CapabilityOut>"))
        #expect(responseBody.contains("<p:JobListResponse "))
        #expect(responseBody.hasSuffix("</s:Envelope>\r\n"))
        #expect(EpsonPushScan.Headers(header + Data("\r\ncontent-length: 1".utf8)) == nil)
        #expect(EpsonPushScan.Request(body: Data("<!DOCTYPE Test>".utf8) + body) == nil)
    }

    @Test func onlyThePushOperationHasAJobNumber() throws {
        let body = Data("""
            <s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope"><s:Body>
            <p:PushScan xmlns:p="http://schema.epson.net/EpsonNet/Scan/2004/pushscan">
            <ProductNameIn>PID 016B</ProductNameIn><JobNumberIn>0</JobNumberIn>
            </p:PushScan></s:Body></s:Envelope>
            """.utf8)
        let request = try #require(EpsonPushScan.Request(body: body))
        #expect(request.kind == .push)
        #expect(request.jobNumber == 0)
        for invalid in ["<JobNumberIn>1</JobNumberIn><JobNumberIn>0</JobNumberIn>",
                        "<JobNumberIn>0<extra>1</extra></JobNumberIn>",
                        "<JobNumberIn>+0</JobNumberIn>",
                        "<ProductNameIn>PID 016B</ProductNameIn><JobNumberIn>0</JobNumberIn>"] {
            let xml = String(decoding: body, as: UTF8.self)
                .replacingOccurrences(of: "<JobNumberIn>0</JobNumberIn>", with: invalid)
            #expect(EpsonPushScan.Request(body: Data(xml.utf8)) == nil)
        }
    }
}

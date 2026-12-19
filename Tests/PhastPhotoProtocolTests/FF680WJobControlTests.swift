import Foundation
import Testing
import PhastPhotoProtocol

@Suite struct FF680WJobControlTests {
    @Test func shortLockIsIndependentOfAcquisition() {
        let lock = FF680WJobControl.lock
        #expect(lock.type == .lock)
        #expect(lock.payload == Data([1, 0xa0, 4, 0, 0, 0, 30]))
        #expect(ISPacket.lock().payload == Data([1, 0xa0, 4, 0, 0, 1, 0x2c]))
    }

    @Test func jobListWrite() {
        let step = FF680WJobControl.writeJob
        let record = "4a4f425700000000000000000000000000000000011a18000000000a0000440075006d006d00790003000000020000020100"
        let hex = step.request.encoded.map { String(format: "%02x", $0) }.joined()
        #expect(hex == "49532300000c0000003a00000000003200000000" + record)
        #expect(step.request.type.reply.rawValue == 0xa300)
        #expect(step.replyLength == 0)
    }

    @Test func pushScanRead() {
        let step = FF680WJobControl.readJob
        #expect(step.request.encoded == Data([
            0x49, 0x53, 0x23, 0, 0, 12, 0, 0, 0, 12, 0, 0,
            0, 0, 0, 4, 0, 0, 0, 8, 0x4a, 0x4f, 0x42, 0x52
        ]))
        #expect(step.replyLength == 8)
    }

    @Test func pairingWritesOnlyTheSuppliedName() {
        let name = Array("PhotoReceiver01".utf8)
        let bytes = WindowsPairing.setRequest(name, id: 1)
        let prefix: [UInt8] = [
            0x30, 0x3b, 2, 1, 0, 4, 5, 0x65, 0x70, 0x73, 0x6f, 0x6e,
            0xa3, 0x2f, 2, 1, 1, 2, 1, 0, 2, 1, 0, 0x30, 0x24, 0x30, 0x22,
            6, 15, 0x2b, 6, 1, 4, 1, 0x89, 0x60, 1, 1, 3, 1, 10, 2, 5, 0, 4, 15
        ]
        #expect(bytes == Data(prefix + name))
    }
}

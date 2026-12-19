import Foundation

/// The single FF-680W destination binding observed in the Windows trace.
public enum WindowsPairing {
    public static let oid: SNMPOID = "1.3.6.1.4.1.1248.1.1.3.1.10.2.5.0"

    public static func setRequest(_ name: [UInt8], id: Int32) -> Data {
        let binding = SNMP.tlv(0x30, SNMP.encodeOID(oid) + SNMP.tlv(4, name))
        let fields = SNMP.encodeInteger(Int64(id)) + SNMP.encodeInteger(0) + SNMP.encodeInteger(0)
        let pdu = SNMP.tlv(0xa3, fields + SNMP.tlv(0x30, binding))
        let community = SNMP.tlv(4, Array(SNMP.defaultPairingCommunity.utf8))
        return Data(SNMP.tlv(0x30, SNMP.encodeInteger(0) + community + pdu))
    }
}

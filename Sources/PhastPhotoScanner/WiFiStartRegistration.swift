import Foundation
import PhastPhotoProtocol

/// The registry holds one receiver name. None of these errors include that private name.
public enum WiFiStartRegistrationError: Error, LocalizedError, Equatable {
    case invalidName, invalidResponse, destinationChanged, rejected, unverified, notRegistered

    public var errorDescription: String? {
        switch self {
        case .invalidName: "Choose a Wi-Fi Start name of 1–15 printable ASCII characters without parentheses."
        case .invalidResponse: "The scanner did not report a valid Wi-Fi Start destination."
        case .destinationChanged: "The Wi-Fi Start destination differs from the expected one. Check it before replacing it."
        case .rejected: "The scanner rejected the Wi-Fi Start registration."
        case .unverified: "The registration may have changed. Read the scanner's Wi-Fi Start destination again before retrying."
        case .notRegistered: "This receiver is not registered for Wi-Fi Start. Check the destination and claim the scanner first."
        }
    }
}

extension WiFiScanButton {
    /// Stable for this app installation. Use an explicit name if the app manages its own identity.
    public static let localReceiverName: String = {
        let key = "PhastPhoto.WiFiStart.receiverName"
        if let name = UserDefaults.standard.string(forKey: key) { return name }
        let name = "PP-" + UUID().uuidString.suffix(12)
        UserDefaults.standard.set(name, forKey: key)
        return name
    }()

    /// Read the stored name exactly. Only an empty OCTET STRING means unregistered.
    public func startDestination() async throws -> String? {
        let host = try await ScannerHealthReader.resolveHost(of: endpoint, timeout: .seconds(5))
        return try await Self.destination(host: host)
    }

    static func destination(host: String) async throws -> String? {
        let client = pairingClient(host)
        defer { Task { await client.close() } }
        return try await StartRegistration.read(using: client)
    }

    static func requireRegistration(host: String, name: String) async throws {
        let client = pairingClient(host)
        defer { Task { await client.close() } }
        try await StartRegistration.requireReceiver(name, using: client)
    }

    private static func pairingClient(_ host: String) -> SNMPClient {
        SNMPClient(host: host, port: SNMP.port, community: SNMP.defaultPairingCommunity, timeout: .seconds(2))
    }

    /// Register the receiver for future presses, including after power cycling. Check the
    /// actual product at the resolved address before writing. A scan lock is only needed for INFO.
    public func claim(replacing previous: String? = nil) async throws {
        try StartRegistration.validate(receiverName)
        try Task.checkCancellation()
        let host = try await ScannerHealthReader.resolveHost(of: endpoint, timeout: .seconds(5))
        let client = Self.pairingClient(host)
        defer { Task { await client.close() } }
        try await StartRegistration.claim(receiverName, replacing: previous, using: client) {
            let transport = NetworkTransport(host: host, timeout: .seconds(5))
            try await ScannerSession.withSession(transport: transport, requiredModel: "FF-680W") { _ in }
        }
    }
}

protocol StartRegistrationClient: SNMPExchanging {
    func setDestination(_ name: String) async throws -> SNMPPDU
}

extension SNMPClient: StartRegistrationClient {}

enum StartRegistration {
    static func validate(_ name: String) throws {
        // 15 bytes is the length of the working FastFoto example. Never truncate or pad a name.
        guard (1...15).contains(name.utf8.count), !name.allSatisfy({ $0 == " " }),
              name.utf8.allSatisfy({ (32...126).contains($0) && $0 != 40 && $0 != 41 }) else {
            throw WiFiStartRegistrationError.invalidName
        }
    }

    private static func destination(_ pdu: SNMPPDU) throws -> String? {
        guard pdu.kind == .getResponse, pdu.errorStatus == 0, pdu.errorIndex == 0, pdu.bindings.count == 1,
              let field = pdu.bindings.first, field.oid == WindowsPairing.oid,
              case .octets(let bytes) = field.value, bytes.allSatisfy({ (32...126).contains($0) }) else {
            throw WiFiStartRegistrationError.invalidResponse
        }
        return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
    }

    static func read(using client: any SNMPExchanging) async throws -> String? {
        try await destination(client.exchange(.getRequest, oids: [WindowsPairing.oid]))
    }

    static func requireReceiver(_ name: String, using client: any SNMPExchanging) async throws {
        try validate(name)
        guard try await read(using: client) == name else { throw WiFiStartRegistrationError.notRegistered }
    }

    static func claim(_ name: String, replacing previous: String?, using client: any StartRegistrationClient,
                      verifyModel: () async throws -> Void) async throws {
        try validate(name)
        let current = try await read(using: client)
        guard current != name else { return }
        guard current == previous else { throw WiFiStartRegistrationError.destinationChanged }
        try await verifyModel()
        // INFO can take time. Refuse a stale confirmation immediately before the one SET.
        guard try await read(using: client) == previous else { throw WiFiStartRegistrationError.destinationChanged }
        try Task.checkCancellation()
        do {
            let response = try await client.setDestination(name)
            guard response.errorStatus == 0 else { throw WiFiStartRegistrationError.rejected }
            guard try destination(response) == name else { throw WiFiStartRegistrationError.unverified }
        } catch ScannerError.timedOut {
            // The write may have succeeded. Resolve the uncertainty with a fresh GET below.
        } catch WiFiStartRegistrationError.rejected {
            throw WiFiStartRegistrationError.rejected
        } catch {
            throw WiFiStartRegistrationError.unverified
        }
        guard (try? await read(using: client)) == name else { throw WiFiStartRegistrationError.unverified }
    }
}

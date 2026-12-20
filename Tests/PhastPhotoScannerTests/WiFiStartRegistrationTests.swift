import Foundation
import Network
@testable import PhastPhotoProtocol
@testable import PhastPhotoWiFi
import PhastPhotoTesting
import Testing

private actor RegistrationAgent: StartRegistrationClient {
    enum Behaviour { case failedReadback, normal, noReply, stale, rejected, wrongEcho, invalidRead }
    var name: String
    let behaviour: Behaviour
    private(set) var writes: [String] = []
    private(set) var reads = 0

    init(_ name: String = "", _ behaviour: Behaviour = .normal) {
        self.name = name
        self.behaviour = behaviour
    }

    private func reply(_ value: String, error: Int = 0) -> SNMPPDU {
        SNMPPDU(kind: .getResponse, requestID: 1, errorStatus: error, errorIndex: 0,
                bindings: [.init(oid: WindowsPairing.oid, value: .octets(Array(value.utf8)))])
    }

    func exchange(_ kind: SNMPPDU.Kind, oids: [SNMPOID]) async throws -> SNMPPDU {
        #expect(kind == .getRequest && oids == [WindowsPairing.oid])
        reads += 1
        return reply(name, error: behaviour == .invalidRead || (behaviour == .failedReadback && reads > 2) ? 2 : 0)
    }

    func changeOwner() { name = "Third" }

    func setDestination(_ value: String) async throws -> SNMPPDU {
        writes.append(value)
        switch behaviour {
        case .normal: name = value
        case .noReply: name = value; throw ScannerError.timedOut
        case .wrongEcho: return reply("SomebodyElse")
        case .rejected: return reply(value, error: 3)
        default: break
        }
        return reply(value)
    }
}

@Suite struct WiFiStartRegistrationTests {
    @Test func explicitReleaseChecksOwnerAndRequiresPositiveReadback() async throws {
        let agent = RegistrationAgent("Mine")
        try await StartRegistration.replace(nil, replacing: "Mine", using: agent) {}
        #expect(await agent.writes == [""])
        #expect(try await StartRegistration.read(using: agent) == nil)
        for destination in [nil, "Previous"] {
            let changed = RegistrationAgent("Mine")
            await #expect(throws: WiFiStartRegistrationError.destinationChanged) {
                try await StartRegistration.replace(destination, replacing: "Mine", using: changed) {
                    await changed.changeOwner()
                }
            }
            #expect(await changed.writes.isEmpty)
        }
        let missing = RegistrationAgent("Mine", .failedReadback)
        await #expect(throws: WiFiStartRegistrationError.unverified) {
            try await StartRegistration.replace(nil, replacing: "Mine", using: missing) {}
        }
    }

    @Test func staleAddressCannotClaimSecondScanner() async throws {
        let other = RegistrationAgent("Old")
        for serial in [nil, "Second"] {
            await #expect(throws: WiFiStartRegistrationError.targetChanged) {
                try await StartRegistration.replace("Mine", replacing: "Old", using: other) {
                    try WiFiScanButton.checkSerial("First", actual: serial)
                }
            }
        }
        #expect(await other.writes.isEmpty)
        try WiFiScanButton.checkSerial("First", actual: "First")
    }

    @Test func listenerRefusesReassignment() async throws {
        let agent = RegistrationAgent("Mine")
        try await StartRegistration.requireReceiver("Mine", using: agent)
        await agent.changeOwner()
        await #expect(throws: WiFiStartRegistrationError.notRegistered) {
            try await StartRegistration.requireReceiver("Mine", using: agent)
        }
        #expect(await agent.writes.isEmpty)
    }

    @Test func claimAndRestoreExactName() async throws {
        let agent = RegistrationAgent("Old.Mac.")
        try await StartRegistration.replace("Receiver01", replacing: "Old.Mac.", using: agent) {}
        #expect(await agent.reads == 3)
        try await StartRegistration.replace("Receiver01", replacing: nil, using: agent) { Issue.record("already registered") }
        try await StartRegistration.replace("Old.Mac.", replacing: "Receiver01", using: agent) {}
        #expect(await agent.writes == ["Receiver01", "Old.Mac."])
        #expect(await agent.name == "Old.Mac.")
    }

    @Test func otherReceiversRequireExactConfirmation() async {
        let agent = RegistrationAgent("Other")
        for previous: String? in [nil, "other", "Other."] {
            await #expect(throws: WiFiStartRegistrationError.destinationChanged) {
                try await StartRegistration.replace("Mine", replacing: previous, using: agent) {}
            }
        }
        await #expect(throws: WiFiStartRegistrationError.destinationChanged) {
            try await StartRegistration.replace("Mine", replacing: "Other", using: agent) { await agent.changeOwner() }
        }
        #expect(await agent.writes.isEmpty)
    }

    @Test func refusesInvalidOrUnsupportedTargets() async throws {
        let agent = RegistrationAgent()
        for value in ["", " ", "A(B)", "a\nb", "é", "1234567890123456"] {
            await #expect(throws: WiFiStartRegistrationError.invalidName) {
                try await StartRegistration.replace(value, replacing: nil, using: agent) {}
            }
        }
        #expect(await agent.reads == 0)
        await #expect(throws: ScannerError.self) {
            try await StartRegistration.replace("Mine", replacing: nil, using: agent) { throw ScannerError.unsupportedModel("ES-400") }
        }
        #expect(await agent.writes.isEmpty)
        let missing = RegistrationAgent("", .invalidRead)
        await #expect(throws: WiFiStartRegistrationError.invalidResponse) {
            try await StartRegistration.replace("Mine", replacing: nil, using: missing) {}
        }
        #expect(await missing.writes.isEmpty)
    }

    @Test func unclaimedAndLostReply() async throws {
        for behaviour in [RegistrationAgent.Behaviour.normal, .noReply] {
            let agent = RegistrationAgent("", behaviour)
            #expect(try await StartRegistration.read(using: agent) == nil)
            try await StartRegistration.replace("Mine", replacing: nil, using: agent) {}
            #expect(await agent.name == "Mine")
            #expect(await agent.writes == ["Mine"])
        }
    }

    @Test func verificationRequiresEchoAndIndependentRead() async {
        for behaviour in [RegistrationAgent.Behaviour.stale, .rejected, .wrongEcho] {
            let agent = RegistrationAgent("", behaviour)
            let failure = behaviour == .rejected ? WiFiStartRegistrationError.rejected : .unverified
            await #expect(throws: failure) {
                try await StartRegistration.replace("Mine", replacing: nil, using: agent) {}
            }
            #expect(await agent.writes == ["Mine"])
        }
    }

    @Test func rememberedScannerSurvivesRenameAndBusyState() throws {
        func scanner(_ name: String, _ uuid: String?, _ availability: String) -> DiscoveredScanner {
            var txt = ["mdl": "FF-680W", "scannerAvailable": availability]
            txt["UUID"] = uuid
            return DiscoveredScanner(name: name, endpoint: .service(name: name, type: "_scanner._tcp", domain: "local.", interface: nil), txtRecord: txt)
        }
        let chosen = scanner("Desk", "abcd", "1")
        let saved = try JSONDecoder().decode(RememberedScanner.self, from: JSONEncoder().encode(chosen.remembered))
        let busy = scanner("New name", "ABCD", "0")
        #expect(busy.isAvailable == false && ScannerDiscovery.ModelFilter.supported.matches(busy))
        #expect(saved.matches(busy))
        #expect(!saved.matches(scanner("Desk", "other", "1")))
        #expect(!saved.matches(scanner("Desk", nil, "1")))
        #expect(scanner("Desk", nil, "?").isAvailable == nil)
        #expect(scanner("Desk", nil, "?").remembered.matches(scanner("Desk", nil, "0")))
    }

    @Test(.loopbackSockets) func suppliedTransportRejectsReassignedAddressBeforeFeeding() async throws {
        let server = try ISTestServer(scanner: SimulatedScanner())
        let port = try await server.start()
        defer { server.stop() }
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        let transport = NetworkTransport(startEndpoint: endpoint, serial: "First")
        await #expect(throws: WiFiStartRegistrationError.targetChanged) {
            try await ScannerSession.withSession(transport: transport, requiredModel: .unchecked) { _ in
                Issue.record("must reject before acquisition")
            }
        }
    }

    @Test(.loopbackSockets) func availabilityDoesNotClaim() async throws {
        let server = try ISTestServer(scanner: SimulatedScanner(), hello: Data([1,4,0x81,0,1,1,1,4,192,0,2,7]))
        let port = try await server.start()
        defer { server.stop() }
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        let scanner = DiscoveredScanner(name: "Desk", endpoint: endpoint, txtRecord: ["mdl": "FF-680W"])
        #expect(try await scanner.readAvailability() == .busy(holder: "192.0.2.7"))
        #expect(server.packets.isEmpty)
        #expect(ScannerHello(payload: Data([1,4,0,0,0])).availability == .available)
        #expect(ScannerHello(payload: Data()).availability == .unknown)
    }
}

import Foundation
import Network
import PhastPhotoProtocol

/// Save locally to recognise a user's selection. This is a device identifier, not a reservation.
public struct RememberedScanner: Codable, Hashable, Sendable {
    public let name: String
    public let model: String?
    public let uuid: String?

    /// Prefer the Bonjour UUID across renames and address changes. Never fall back to
    /// the name when a previously advertised UUID is missing or different.
    public func matches(_ scanner: DiscoveredScanner) -> Bool {
        guard model == scanner.model else { return false }
        if let uuid { return uuid == scanner.remembered.uuid }
        return name == scanner.name
    }
}

/// A scanner advertising Bonjour `_scanner._tcp` (the FF-680W announces itself as "EPSON FF-680W", port 1865;
/// SANE's epsonds backend finds the other ESC/I-2 models the same way).
public struct DiscoveredScanner: Hashable, Sendable {
    /// The Bonjour instance name.
    public let name: String
    /// Connect to this with ``NetworkTransport/init(endpoint:timeout:pollInterval:)``; it follows the scanner
    /// to a new address after DHCP changes.
    public let endpoint: NWEndpoint
    public let txtRecord: [String: String]

    public init(name: String, endpoint: NWEndpoint, txtRecord: [String: String] = [:]) {
        self.name = name
        self.endpoint = endpoint
        self.txtRecord = txtRecord
    }

    init?(result: NWBrowser.Result) {
        guard case .service(let name, _, _, _) = result.endpoint else { return nil }
        var txt: [String: String] = [:]
        if case .bonjour(let record) = result.metadata { txt = record.dictionary }
        self.init(name: name, endpoint: result.endpoint, txtRecord: txt)
    }

    /// Model from the TXT record (`mdl`), such as `FF-680W`.
    public var model: String? { txtRecord["mdl"] }
    /// The listed ESC/I-2 model this is, from ``model``; `nil` for any other scanner.
    public var knownModel: ScannerModel? { model.flatMap(ScannerModel.named) }
    /// `scannerAvailable` from the TXT record, if present.
    public var isAvailable: Bool? {
        switch txtRecord["scannerAvailable"] {
        case "1": true
        case "0": false
        default: nil
        }
    }
    public var isEpson: Bool { name.uppercased().contains("EPSON") }

    /// Keep this in app storage if the user wants the same scanner next time.
    public var remembered: RememberedScanner {
        let id = txtRecord.first { $0.key.lowercased() == "uuid" }?.value
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return RememberedScanner(name: name, model: model, uuid: id == "" ? nil : id)
    }

    /// A fresh lock check. No registration, lock request or feeder command.
    public func readAvailability(timeout: Duration = .seconds(5)) async throws -> ScannerHello.Availability {
        try await NetworkTransport(endpoint: endpoint, timeout: timeout).readAvailability()
    }

    /// Read firmware and counts without a scan lock by default. Maintenance mode takes a
    /// short lock and includes the FF-680W roller warning threshold. Timeout applies to SNMP.
    public func readHealth(community: String = "public", timeout: Duration = .seconds(2),
                           viaMaintenance: Bool = false) async throws -> ScannerHealth {
        if viaMaintenance {
            return try await ScannerSession.withSession(transport: NetworkTransport(endpoint: endpoint),
                                                        requiredModel: "FF-680W") {
                try await $0.maintenanceReport()
            }
        }
        return try await ScannerHealthReader(scanner: self, community: community, timeout: timeout).read()
    }

    /// Read the FF-680W's Wi-Fi Start destination without registering this app.
    public func startDestination() async throws -> String? {
        guard knownModel == .ff680w else { throw ScannerError.unsupportedModel(model) }
        return try await WiFiScanButton(endpoint: endpoint).startDestination()
    }

    /// Register this receiver on the FF-680W. To replace a different destination, pass
    /// the exact previous name shown to the user. The returned listener uses the verified name.
    @discardableResult
    public func claim(as receiver: String = WiFiScanButton.localReceiverName,
                      replacing previous: String? = nil) async throws -> WiFiScanButton {
        guard knownModel == .ff680w else { throw ScannerError.unsupportedModel(model) }
        let button = WiFiScanButton(endpoint: endpoint, receiverName: receiver)
        try await button.claim(replacing: previous)
        return button
    }
}

/// Why browsing could not start or continue.
public enum DiscoveryError: Error, Sendable, LocalizedError {
    /// The user refused (or the system blocks) local network access: browsing sits in `NWBrowser`'s
    /// `.waiting` state with a "policy denied" DNS error. On iOS: Settings > the app > Local Network. Needs
    /// `NSLocalNetworkUsageDescription` and `_scanner._tcp` under `NSBonjourServices` in Info.plist.
    case localNetworkDenied
    /// Browsing is waiting for something else, such as Wi-Fi being off.
    case waiting(String)
    case failed(String)

    /// `kDNSServiceErr_PolicyDenied`
    static let policyDeniedCode: Int32 = -65570

    /// The error for a `.waiting` or `.failed` browser state.
    static func make(from error: NWError, waiting: Bool) -> DiscoveryError {
        if case .dns(let code) = error, code == policyDeniedCode { return .localNetworkDenied }
        return waiting ? .waiting(String(describing: error)) : .failed(String(describing: error))
    }

    public var errorDescription: String? {
        switch self {
        case .localNetworkDenied:
            "Local network access is turned off for this app, so scanners can't be found. Allow it in Settings > Privacy & Security > Local Network."
        case .waiting(let reason): "Can't browse for scanners yet (is Wi-Fi on?): \(reason)."
        case .failed(let reason): "Browsing for scanners failed: \(reason)."
        }
    }
}

public enum ScannerDiscovery {
    public static let serviceType = "_scanner._tcp"
    /// The TXT `mdl` value of the FF-680W.
    @available(*, deprecated, message: "Use ScannerModel.ff680w.name; other ESC/I-2 models are listed in ScannerModel.all")
    public static let supportedModel = "FF-680W"

    /// Which advertised scanners to list.
    public enum ModelFilter: Hashable, Sendable {
        /// A TXT `mdl` in ``ScannerModel/all`` (the default): the ESC/I-2 scanners this package drives. Only the
        /// FF-680W has been tested.
        case supported
        /// TXT `mdl == "FF-680W"`: the tested model only.
        case ff680w
        /// Any Epson scanner.
        case epson
        /// Every `_scanner._tcp` service.
        case all

        public func matches(_ scanner: DiscoveredScanner) -> Bool {
            switch self {
            case .supported: scanner.knownModel != nil
            case .ff680w: scanner.model == ScannerModel.ff680w.name
            case .epson: scanner.isEpson
            case .all: true
            }
        }
    }

    /// The scanners currently on the network, updated as they come and go. Browsing stops when the
    /// consuming task ends or is cancelled. Only the models in ``ScannerModel/all`` are listed unless `filter` says
    /// otherwise.
    ///
    /// On iOS the first browse shows the local network permission prompt. If it is refused the stream
    /// throws ``DiscoveryError/localNetworkDenied`` (other `.waiting` states throw ``DiscoveryError/waiting(_:)``).
    public static func scanners(filter: ModelFilter = .supported) -> AsyncThrowingStream<[DiscoveredScanner], Error> {
        AsyncThrowingStream { continuation in
            let browser = NWBrowser(for: .bonjourWithTXTRecord(type: serviceType, domain: nil), using: NWParameters())
            browser.browseResultsChangedHandler = { results, _ in
                let found = results
                    .compactMap(DiscoveredScanner.init(result:))
                    .filter(filter.matches)
                    .sorted { $0.name < $1.name }
                continuation.yield(found)
            }
            browser.stateUpdateHandler = { state in
                switch state {
                case .failed(let error): continuation.finish(throwing: DiscoveryError.make(from: error, waiting: false))
                case .waiting(let error): continuation.finish(throwing: DiscoveryError.make(from: error, waiting: true))
                default: break
                }
            }
            continuation.onTermination = { _ in browser.cancel() }
            browser.start(queue: DispatchQueue(label: "PhastPhotoScanner.Discovery"))
        }
    }

    /// Epson-only or everything, like the first version of this API. Prefer ``scanners(filter:)``.
    public static func scanners(epsonOnly: Bool) -> AsyncThrowingStream<[DiscoveredScanner], Error> {
        scanners(filter: epsonOnly ? .epson : .all)
    }

    /// The first scanner found (a listed ESC/I-2 model unless `filter` says otherwise), or `nil` if none appears
    /// within `timeout`.
    public static func firstScanner(timeout: Duration = .seconds(3), filter: ModelFilter = .supported) async throws -> DiscoveredScanner? {
        try await locate(remembered: nil, timeout: timeout, filter: filter)
    }

    /// Look for the selected scanner, even when busy. Returns nil if it is missing.
    /// Pass nil to take the first matching model when there is no saved selection.
    public static func locate(remembered: RememberedScanner?, timeout: Duration = .seconds(3),
                              filter: ModelFilter = .supported) async throws -> DiscoveredScanner? {
        try await withThrowingTaskGroup(of: DiscoveredScanner?.self) { group in
            group.addTask {
                for try await list in scanners(filter: filter) {
                    if let first = list.first(where: { remembered?.matches($0) ?? true }) { return first }
                }
                return nil
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                return nil
            }
            let result = try await group.next() ?? nil
            group.cancelAll()
            return result
        }
    }
}

import Foundation
import PhastPhotoWiFi

public enum Documents {
    public enum Failure: Error { case noScanner }

    /// Optional SNMP read. A scanner may allow scanning while blocking SNMP.
    public static func rollerUsage(host: String) async throws -> Int? {
        try await ScannerHealthReader(host: host).read().rollerKit?.used
    }

    /// Pass a host to skip Bonjour. Use a new directory for each stack.
    public static func scan(host: String? = nil, into folder: URL) async throws {
        let transport: NetworkTransport
        if let host {
            transport = NetworkTransport(host: host)
        } else {
            guard let scanner = try await ScannerDiscovery.firstScanner() else { throw Failure.noScanner }
            transport = NetworkTransport(endpoint: scanner.endpoint)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await ScannerSession.withSession(transport: transport) { session in
            let capabilities = try await session.scannerCapabilities()
            try capabilities.validate(.document)
            for try await page in session.pages(.document) {
                try Task.checkCancellation()
                let file = folder.appending(path: "\(page.index + 1)-\(page.side.rawValue).jpg")
                try page.jpeg.write(to: file, options: .withoutOverwriting)
            }
            try Task.checkCancellation()
        }
    }
}

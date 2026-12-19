import Foundation
import Observation
import os
import PhastPhotoImaging
import PhastPhotoPipeline
import PhastPhotoProtocol
import PhastPhotoScanner
import PhastPhotoVision
import UIKit

struct LogLine: Identifiable, Sendable {
    let id = UUID()
    let time: Date
    let text: String
}

struct InfoField: Identifiable, Sendable {
    let id = UUID()
    let key: String
    let value: String
}

/// Everything the harness does, on the main actor. Scanner and pipeline work runs in tasks and reports back
/// here; the views only read state and call these methods.
@MainActor @Observable
final class HarnessModel {
    enum DiscoveryState: Equatable {
        case idle, browsing, stopped
        /// `DiscoveryError.localNetworkDenied`: the user refused the prompt, or turned access off later.
        case denied
        case waiting(String)
        case failed(String)
    }

    /// How to reach the scanner.
    enum Connection: String, CaseIterable, Identifiable {
        case wifi = "Wi-Fi", usb = "USB"
        var id: String { rawValue }
    }

    private enum ScannerTarget {
        case bonjour(DiscoveredScanner), address(String), usb

        var name: String {
            switch self {
            case .bonjour(let scanner): scanner.name
            case .address(let host): host
            case .usb: "the scanner over USB"
            }
        }
    }

    /// Wi-Fi by default; USB is offered when this build embeds the driver (the PhastPhotoHarnessUSB target).
    var connection: Connection = .wifi
    /// Whether the driver answers for a plugged-in scanner (enabled in Settings and the scanner attached).
    private(set) var usbPresent = false

    /// The embedded driver's bundle ID: the app's plus ".Driver", the convention in Drivers/PhastPhotoUSBDriver.
    static var driverBundleID: String? { Bundle.main.bundleIdentifier.map { $0 + ".Driver" } }

    /// True when the app carries a driver extension (only the USB target does).
    static let embedsUSBDriver: Bool = {
        let folder = Bundle.main.bundleURL.appendingPathComponent("SystemExtensions")
        let items = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return items.contains { $0.hasSuffix(".dext") }
    }()

    // Discovery
    var discovery: DiscoveryState = .idle
    var scanners: [DiscoveredScanner] = []
    /// Keep the selection when it disappears from Bonjour so its offline state stays visible.
    var selected: DiscoveredScanner?
    /// Skips Bonjour: an IP address or host name typed by hand.
    var manualHost = ""
    var allModels = false

    // Scanner queries
    var infoFields: [InfoField] = []
    var statusText: String?
    var queryRunning: String?

    // Scan and pipeline settings
    var dpi = 300
    var sideMode: SideMode = .both
    var album = ""
    var enhance = false
    var autoRotate = true

    // Progress
    private(set) var isScanning = false
    private(set) var isProcessing = false
    private(set) var scanProgress: String?
    private(set) var records: [PrintRecord] = []
    private(set) var logLines: [LogLine] = []

    private var browseTask: Task<Void, Never>?
    private var scanTask: Task<Void, Never>?
    private var activeSession: ScannerSession?
    private var usbModel: ScannerModel?
    private var manualScanner: (host: String, model: ScannerModel, isConnected: Bool)?
    private var sampleSeed = 0
    private let logger = Logger(subsystem: "PhastPhotoHarness", category: "harness")

    static let resolutions = [300, 600] + ScanSettings.supportedResolutions.filter { $0 != 300 && $0 != 600 }

    #if DEBUG
    static let buildConfiguration = "Debug"
    #else
    static let buildConfiguration = "Release"
    #endif

    init() {
        log("launched: \(Self.deviceDescription), \(Self.buildConfiguration) build"
            + (Self.embedsUSBDriver ? ", with the USB driver" : ""))
        if Self.buildConfiguration == "Debug" {
            log("note: Debug builds run the imaging loops about 200 times slower; measure with Release")
        }
    }

    /// Hardware model, OS and memory; no device name.
    static var deviceDescription: String {
        var system = utsname()
        uname(&system)
        let machine = withUnsafeBytes(of: &system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let ram = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
        var text = "\(machine), \(UIDevice.current.systemName) \(UIDevice.current.systemVersion), "
            + String(format: "%.0f GB RAM", ram)
        let available = MemoryMeter.available()
        if available > 0 { text += ", \(MemoryMeter.megabytes(available)) available to the app" }
        return text
    }

    var isBusy: Bool { isScanning || isProcessing || queryRunning != nil }

    // MARK: - Log

    func log(_ text: String) {
        let line = LogLine(time: Date(), text: text)
        logLines.append(line)
        if logLines.count > 1000 { logLines.removeFirst(logLines.count - 1000) }
        logger.notice("\(text, privacy: .public)")
        Storage.append("\(line.time.formatted(.iso8601)) \(text)", to: Storage.logFile)
    }

    // MARK: - Discovery

    func startBrowsing() {
        browseTask?.cancel()
        scanners = []
        discovery = .browsing
        let filter: ScannerDiscovery.ModelFilter = allModels ? .all : .supported
        log("browsing \(ScannerDiscovery.serviceType) (\(allModels ? "all models" : "Epson ESC/I-2 models"))")
        browseTask = Task {
            do {
                for try await list in ScannerDiscovery.scanners(filter: filter) {
                    guard !Task.isCancelled else { return }
                    scanners = list
                    if let current = selected {
                        if let updated = list.first(where: current.remembered.matches) { selected = updated }
                    } else {
                        selected = list.first
                    }
                    log(list.isEmpty ? "no scanners listed" : "found: " + list.map(\.name).joined(separator: ", "))
                }
            } catch DiscoveryError.localNetworkDenied {
                guard !Task.isCancelled else { return }
                discovery = .denied
                log("discovery: local network access denied (DiscoveryError.localNetworkDenied)")
                return
            } catch let error as DiscoveryError {
                guard !Task.isCancelled else { return }
                switch error {
                case .waiting(let reason): discovery = .waiting(reason)
                default: discovery = .failed(error.localizedDescription)
                }
                log("discovery: \(error.localizedDescription)")
                return
            } catch {
                guard !Task.isCancelled else { return }
                discovery = .failed("\(error)")
                log("discovery failed: \(error)")
                return
            }
            if !Task.isCancelled, discovery == .browsing { discovery = .stopped }
        }
    }

    func stopBrowsing() {
        browseTask?.cancel()
        browseTask = nil
        if discovery == .browsing { discovery = .stopped }
        log("stopped browsing")
    }

    func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }

    private struct NoTarget: LocalizedError {
        var errorDescription: String? { "Find a scanner first, or type its address." }
    }

    private struct NoUSBScanner: LocalizedError {
        var errorDescription: String? { ScannerConnection.noUSBMessage }
    }

    private var scannerTarget: ScannerTarget? {
        if connection == .usb { return .usb }
        let host = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if !host.isEmpty { return .address(host) }
        return selected.map(ScannerTarget.bonjour)
    }

    var scannerArtwork: (model: ScannerModel, isConnected: Bool)? {
        switch scannerTarget {
        case .bonjour(let scanner):
            // A listed scanner can be busy or have an empty feeder and still be online.
            return scanner.knownModel.map { ($0, scanners.contains(scanner)) }
        case .address(let host):
            guard let manualScanner, manualScanner.host == host else { return nil }
            return (manualScanner.model, manualScanner.isConnected)
        case .usb:
            return usbModel.map { ($0, usbPresent) }
        case nil:
            return nil
        }
    }

    private func makeConnection() throws -> (ScannerTarget, any ScannerTransport) {
        guard let target = scannerTarget else { throw NoTarget() }
        switch target {
        case .usb:
            refreshUSB()
            guard usbPresent else { throw NoUSBScanner() }
            return (target, USBTransport(driverBundleID: Self.driverBundleID))
        case .address(let host):
            return (target, NetworkTransport(host: host))
        case .bonjour(let scanner):
            return (target, NetworkTransport(endpoint: scanner.endpoint))
        }
    }

    /// Asks IOKit whether the driver is running for an attached scanner. Cheap; called before each USB session
    /// and while the USB controls are visible.
    func refreshUSB() {
        let present = USBTransport.isScannerPresent(driverBundleID: Self.driverBundleID)
        if present != usbPresent { log(present ? "USB: scanner found (driver running)" : "USB: no scanner (cable, power or driver)") }
        usbPresent = present
    }

    private func identifyScanner(_ session: ScannerSession, at target: ScannerTarget) async {
        switch target {
        case .bonjour:
            break
        case .address(let host):
            manualScanner = await session.model.map { (host, $0, true) }
        case .usb:
            usbModel = await session.model
        }
    }

    private func refreshConnection(after error: Error, at target: ScannerTarget) {
        switch target {
        case .bonjour:
            break
        case .usb:
            refreshUSB()
        case .address(let host):
            guard manualScanner?.host == host, let error = error as? ScannerError else { return }
            switch error {
            case .connectionFailed, .connectionClosed, .notConnected, .timedOut:
                manualScanner?.isConnected = false
            default:
                break
            }
        }
    }

    // MARK: - Info and status

    func readInfo() {
        query("info") { session in
            let info = try await session.info()
            self.infoFields = info.displayFields(showSerial: false).map { InfoField(key: $0.key, value: $0.value) }
            self.log("info: \(info.productName ?? "?"), firmware \(info.firmwareVersion ?? "?"), "
                + "optical \(info.opticalResolution.map { "\($0) dpi" } ?? "?")")
            if let notice = info.model?.untestedNotice { self.log("note: \(notice)") }
        }
    }

    func readStatus() {
        query("status") { session in
            let status = try await session.status()
            self.statusText = "\(status.friendlyMessage) (\(status))"
            self.log("status: \(status.friendlyMessage) (\(status))")
        }
    }

    private func query(_ name: String, _ body: @escaping (ScannerSession) async throws -> Void) {
        guard !isBusy else { return }
        let target: ScannerTarget
        let transport: any ScannerTransport
        do { (target, transport) = try makeConnection() } catch { log("\(name): \(error.localizedDescription)"); return }
        queryRunning = name
        log("\(name): connecting to \(target.name)")
        Task {
            let clock = ContinuousClock(), start = clock.now
            do {
                try await ScannerSession.withSession(transport: transport) { session in
                    await identifyScanner(session, at: target)
                    try await body(session)
                }
                log("\(name): done in \(Self.seconds(start.duration(to: clock.now)))")
            } catch {
                refreshConnection(after: error, at: target)
                if name == "status" { statusText = Self.describe(error) }
                log("\(name) failed: \(Self.describe(error))")
            }
            queryRunning = nil
        }
    }

    // MARK: - Scan

    private var pipelineSettings: PrintPipelineSettings {
        var settings = PrintPipelineSettings()
        settings.autoRotate = autoRotate
        if enhance { settings.enhancement = EnhancementOptions() }
        let album = album.trimmingCharacters(in: .whitespacesAndNewlines)
        if !album.isEmpty { settings.metadata = PhotoMetadata(album: album) }
        return settings
    }

    /// A scan of the loaded stack with the photo preset (deskew, double-feed level 3) at the chosen
    /// resolution and side mode. Each side is written to Documents/Raw/<stamp> inside the scan loop and
    /// processed on another task.
    func startScan() {
        guard !isBusy else { return }
        let target: ScannerTarget
        let transport: any ScannerTransport
        do { (target, transport) = try makeConnection() } catch { log("scan: \(error.localizedDescription)"); return }
        let mode = sideMode, dpi = dpi
        let settings: ScanSettings = {
            var s = ScanSettings.photoDefaults
            s.resolution = dpi
            return s.with(sideMode: mode)
        }()
        let stamp = Storage.stamp()
        let run = "scan \(stamp), \(dpi) dpi, \(mode.rawValue)"
        let spool = RawSpool(directory: Storage.raw(stamp), mode: mode, stamp: stamp)
        let processor = PrintProcessor(output: Storage.processed, mode: mode, settings: pipelineSettings, stamp: stamp,
                                       label: "scan", run: run, dpi: dpi)
        let queue = ProcessingQueue(processor: processor) { records in await self.received(records) }
        isScanning = true
        isProcessing = true
        scanProgress = "connecting to \(target.name)"
        updateIdleTimer()
        log("\(run): connecting to \(target.name)")

        scanTask = Task {
            let clock = ContinuousClock(), start = clock.now
            let lastPage = OSAllocatedUnfairLock(initialState: start)
            var pages = 0
            do {
                let summary = try await ScannerSession.withSession(transport: transport) { session in
                    self.activeSession = session
                    await self.identifyScanner(session, at: target)
                    self.scanProgress = "scanning"
                    return try await session.scan(settings) { page in
                        let spooled = try spool.write(page)
                        queue.add(spooled, side: page.side)
                        let now = clock.now
                        let gap = lastPage.withLock { last in defer { last = now }; return last.duration(to: now) }
                        await self.pageArrived(spooled, gap: gap)
                    }
                }
                pages = summary.pageCount
                log("\(summary.pageCount) sides scanned in \(Self.seconds(start.duration(to: clock.now)))"
                    + (summary.stoppedEarly ? " (stopped after the current print)" : ""))
            } catch {
                refreshConnection(after: error, at: target)
                log("scan failed: \(Self.describe(error))")
            }
            activeSession = nil
            isScanning = false
            scanProgress = "processing the remaining prints"
            await queue.finish()
            let total = Self.seconds(start.duration(to: clock.now))
            log("\(run): finished in \(total)\(pages > 0 ? ", raw scans in Documents/Raw/\(stamp)" : "")")
            scanProgress = nil
            isProcessing = false
            scanTask = nil
            updateIdleTimer()
        }
    }

    private func pageArrived(_ page: SpooledPage, gap: Duration) {
        scanProgress = "received \(page.name)"
        log(String(format: "page %@ side %@ %d×%d %.1f MB, %@ after the previous; ", page.name, page.side.rawValue,
                   page.width, page.height, Double(page.byteCount) / 1e6, Self.seconds(gap)) + page.stats.summaryLine)
    }

    /// Finishes the print that is feeding, then stops (no jam).
    func stopAfterCurrentPrint() {
        guard let session = activeSession else { return }
        log("stopping after the current print")
        Task { await session.stopAfterCurrentPrint() }
    }

    /// Hard cancel (`CAN `): can jam the scanner mid-page. Here for roadmap 1.1's cancel check.
    func cancelScan() {
        log("cancelling the scan (hard cancel)")
        if let session = activeSession { Task { await session.cancelScan() } } else { scanTask?.cancel() }
    }

    private func received(_ new: [PrintRecord]) {
        for record in new {
            records.insert(record, at: 0)
            log("\(record.label): \(record.summary); \(record.timing)")
            if !record.backText.isEmpty {
                log("\(record.label): back text: \(record.backText.replacingOccurrences(of: "\n", with: " / "))")
            }
            for warning in record.warnings { log("\(record.label): warning: \(warning)") }
            let fields = [Date().formatted(.iso8601), record.label, record.run, "\(record.dpi)", record.scanSize,
                          String(format: "%.3f", record.seconds), String(record.startBytes / 1_048_576),
                          String(record.peakBytes / 1_048_576), String(MemoryMeter.lifetimePeak() / 1_048_576),
                          Self.buildConfiguration, record.summary]
            Storage.append(fields.map(Self.csvField).joined(separator: ","), to: Storage.timingsFile,
                           header: "time,print,run,dpi,scan_size,seconds,start_mb,peak_mb,app_peak_mb,build,result")
        }
    }

    private func updateIdleTimer() {
        // Keep the screen on while the scanner is in use: a locked device suspends the app, and a scan that
        // stops polling mid-page jams the scanner.
        UIApplication.shared.isIdleTimerDisabled = isScanning || isProcessing
    }

    // MARK: - Samples

    /// Runs the pipeline on a synthetic print (picture and back, both mode) at the chosen resolution, through
    /// the same spool and queue as a scan. `again` repeats the previous picture, which should be flagged as a
    /// duplicate.
    func processSample(again: Bool = false) {
        guard !isBusy else { return }
        let repeated = again && sampleSeed > 0
        if !repeated { sampleSeed += 1 }
        let seed = sampleSeed, dpi = dpi
        let stamp = Storage.stamp()
        let run = "sample \(seed)\(repeated ? " again" : ""), \(dpi) dpi, both"
        isProcessing = true
        scanProgress = "drawing sample \(seed) at \(dpi) dpi"
        updateIdleTimer()
        let settings = pipelineSettings
        Task {
            let clock = ContinuousClock(), start = clock.now
            let (picture, back) = await Task.detached(priority: .userInitiated) {
                SampleScans.pair(dpi: dpi, seed: seed)
            }.value
            log("\(run): drawn in \(Self.seconds(start.duration(to: clock.now))) "
                + String(format: "(%.1f + %.1f MB JPEG)", Double(picture.count) / 1e6, Double(back.count) / 1e6))
            scanProgress = "processing sample \(seed)"
            let spool = RawSpool(directory: Storage.raw("sample-\(stamp)"), mode: .both, stamp: stamp)
            let processor = PrintProcessor(output: Storage.samples, mode: .both, settings: settings, stamp: stamp,
                                           label: "sample", run: run, dpi: dpi, firstNumber: seed)
            let queue = ProcessingQueue(processor: processor) { records in await self.received(records) }
            let width = Int(8.5 * Double(dpi)), height = Int(4.8 * Double(dpi))
            do {
                for (side, jpeg) in [(ScanSide.a, back), (ScanSide.b, picture)] {  // the scanner sends A first
                    let page = ScannedPage(index: 0, side: side, width: width, height: height, jpeg: jpeg)
                    queue.add(try spool.write(page), side: side)
                }
            } catch {
                log("sample: couldn't write the raw files: \(error.localizedDescription)")
            }
            await queue.finish()
            scanProgress = nil
            isProcessing = false
            updateIdleTimer()
        }
    }

    /// Times `VisionWarmUp`: the first Vision call after install or reboot.
    func warmUpVision() {
        guard !isBusy else { return }
        isProcessing = true
        scanProgress = "warming up Vision"
        Task {
            let clock = ContinuousClock(), start = clock.now
            await VisionWarmUp.run()
            log("Vision warm-up took \(Self.seconds(start.duration(to: clock.now)))")
            scanProgress = nil
            isProcessing = false
        }
    }

    // MARK: - Files

    func deleteAllFiles() {
        guard !isBusy else { return }
        do {
            try Storage.deleteAll()
            records = []
            logLines = []
            log("deleted everything in Documents")
        } catch {
            log("couldn't delete files: \(error.localizedDescription)")
        }
    }

    // MARK: - Formatting

    static func seconds(_ duration: Duration) -> String {
        String(format: "%.2f s", Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18)
    }

    static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }

    private static func csvField(_ text: String) -> String {
        text.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" })
            ? "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : text
    }
}

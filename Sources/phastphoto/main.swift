// phastphoto: a developer CLI for checking PhastPhotoScanner against a real scanner.
//
//   phastphoto [--host HOST | --usb] discover [--all] | info [--show-serial] | capa | status
//   phastphoto [--scanner NAME | --host HOST | --usb] health [--show-identifiers] [--community NAME | --maintenance]
//   phastphoto [--scanner NAME | --host HOST | --usb] scan [-photo | -document | --preset photos|documents|long-documents] [--dpi N] [--fastfoto-color]
//                                [--sides picture|both|back|fast] [--watch | --on-start] [--out DIR] [--metadata [--metadata-serial]]
//                                [--process PIPELINE...]
//   phastphoto process [--sides MODE] [--out DIR] [--metadata [--metadata-serial]] [PIPELINE...] RAW...
//
//   phastphoto [--scanner NAME | --host HOST] button [--seconds N]
//   phastphoto --usb button [--session | --status] [--seconds N]
//
// `button` prints what the scanner's buttons send on USB (raw packets and what ScanButtonEvent makes of them) until
// Ctrl-C: the check for docs/PLAN.md 13.1. It sends the scanner nothing.
// Without --host the scanner is found with Bonjour (the Epson ESC/I-2 models in ScannerModel.all; `discover --all`
// lists every scanner). Only the FF-680W has been tested: with another model the commands print a note saying so.
// PHASTPHOTO_HOST sets a default host.
// --usb talks to a scanner on this Mac's USB instead (info, capa, status, scan, health).
// The serial number is hidden unless --show-serial is given. `health` reads firmware, roller kit wear and
// other values over SNMP or USB, hiding the serial, address and MAC unless --show-identifiers. `scan --process` saves the untouched scans in
// OUT/raw and runs each print through PrintPipeline while the scan goes on; `process` does the same for raw
// scans saved earlier. --metadata writes the scan's provenance (scanner model and firmware, scan time, dpi, colour,
// side, pixel size) into each saved JPEG as EXIF/TIFF/XMP (ScanProvenance); the serial number only with
// --metadata-serial (processed copies drop a serial their raw carries unless it is given, and one it can't be
// removed from isn't saved). A metadata write that fails is reported and the page saved without it: it never stops a scan.

import Foundation
import os
import PhastPhotoImaging
import PhastPhotoPipeline
import PhastPhotoProtocol
import PhastPhotoScanner

let usage = """
    usage: phastphoto discover [--all] [--details]
           phastphoto [--scanner NAME | --host HOST] registration [--show-identifiers]
           phastphoto (--scanner NAME | --host HOST) claim [--receiver NAME] [--replace]
           phastphoto [--scanner NAME | --host HOST | --usb] info [--show-serial] | capa | status
           phastphoto [--scanner NAME | --host HOST | --usb] health [--show-identifiers] [--community NAME | --maintenance]
           phastphoto [--scanner NAME | --host HOST] button [--seconds N]   (passive Wi-Fi Start check)
           phastphoto --usb button [--session | --status] [--seconds N]
           phastphoto [--scanner NAME | --host HOST | --usb] scan [-photo | -document | --preset photos|documents|long-documents]
                                         [--dpi N] [--quality N]
                                         [--color rgb|gray|red|green|blue | --gray] [--gamma 1.0|1.8] [--fastfoto-color]
                                         [--deskew | --no-deskew] [--double-feed off|1|3] [--crop-margin -20..20]
                                         [--width INCHES] [--length INCHES] [--no-hardware-crop]
                                         [--sides picture|both|back|fast] [--watch | --on-start] [--out DIR]
                                         [--metadata [--metadata-serial]] [--process [PIPELINE OPTIONS]]
           phastphoto [--scanner NAME | --host HOST | --usb] scan --glass [--dpi N] [--quality N] [--color ... | --gray]
                                         [--gamma 1.0|1.8] [--width INCHES] [--length INCHES] [--out DIR] [--metadata ...]
                                         [--process [PIPELINE OPTIONS]]
           phastphoto process [--sides picture|both|back|fast] [--out DIR] [--software-crop]
                              [--metadata [--metadata-serial]]
                              [PIPELINE OPTIONS]
                              RAW-FILE-OR-FOLDER...
           (--single-sided = --sides fast, --picture-only = --sides picture; default --sides both)

    health --maintenance reads the FF-680W roller warning threshold with a short session (automatic on USB).
    discover --details reads FF-680W registration, firmware and sheet counts without claiming it.
    --scanner selects the exact Bonjour name from discover. Claim registers this app for Wi-Fi Start.
    --replace allows replacing another receiver. Use registration to check first.
    -photo or --photo selects 600 dpi, 24-bit RGB, up to 15.5 inches. Load photos face up.
    -document or --document selects 300 dpi, 24-bit RGB, up to 36 inches. Load documents face down.
    Each template enables duplex scanning, hardware crop and deskew. Use --dpi or --color to override the defaults.
    Long documents use the maximum for the selected dpi. Feed one sheet at a time.
    --glass scans the one page on a flatbed, face down: 300 dpi, 24-bit RGB, 8.5 x 11.7 inches. Not yet tried on hardware.
    --on-start: wait for the FF-680W Start button, then scan one stack over Wi-Fi or --usb.

    pipeline options: [--no-crop] [--keep-blank-backs] [--duplicates flag|skip|off] [--enhance] [--no-rotate]
                      [--album TEXT] [--title TEXT] [--description TEXT] [--place TEXT] [--date YYYY[-MM[-DD]]]
                      [--people "A, B"] [--tags "X, Y"]
    """

struct UsageError: Error, CustomStringConvertible {
    let description: String
}

var arguments = Array(CommandLine.arguments.dropFirst())
/// Set when a print failed to process: the run still finishes, but exits with status 1.
var processingFailed = false

@MainActor func option(_ name: String) throws -> String? {
    guard let i = arguments.firstIndex(of: name) else { return nil }
    guard i + 1 < arguments.count else { throw UsageError(description: "\(name) needs a value") }
    defer { arguments.removeSubrange(i ... i + 1) }
    return arguments[i + 1]
}

@MainActor func flag(_ name: String) -> Bool {
    guard let i = arguments.firstIndex(of: name) else { return false }
    arguments.remove(at: i)
    return true
}

/// Where to connect: resolved once, then a fresh transport per session (a watch opens one per stack).
struct Target: Sendable {
    var host: String?
    var scanner: DiscoveredScanner?
    var usb = false

    var receiverKey: String {
        "PhastPhoto.WiFiStart.receiver." + (scanner?.remembered.uuid ?? scanner?.name ?? host ?? "")
    }

    func startButton(receiver: String? = nil) -> WiFiScanButton {
        let name = receiver ?? UserDefaults.standard.string(forKey: receiverKey) ?? WiFiScanButton.localReceiverName
        let endpoint = scanner?.endpoint ?? NetworkTransport(host: host!).endpoint
        return WiFiScanButton(endpoint: endpoint, receiverName: name)
    }

    func makeTransport() -> any ScannerTransport {
        if usb { return USBTransport() }
        if let host { return NetworkTransport(host: host) }
        return NetworkTransport(endpoint: scanner!.endpoint)
    }
}

func registrationStatus(_ destination: String?, receiver: String) -> String {
    guard let destination else { return "unregistered" }
    return destination == receiver ? "this receiver" : "another receiver"
}

func printDiscoveryDetails(_ scanner: DiscoveredScanner) async throws {
    let button = Target(scanner: scanner).startButton()
    do {
        let destination = try await button.startDestination()
        print("  Wi-Fi Start: \(registrationStatus(destination, receiver: button.receiverName))")
    } catch {
        try Task.checkCancellation()
        print("  Wi-Fi Start: unknown")
    }
    do {
        let health = try await scanner.readHealth()
        print("  Firmware: \(health.firmware?.package ?? health.firmware?.main ?? "?")")
        print("  Sheets: \(health.counts?.feederSheets.map(String.init) ?? "?")")
    } catch {
        try Task.checkCancellation()
        print("  Health unavailable")
    }
}

func browse(filter: ScannerDiscovery.ModelFilter) async throws -> [DiscoveredScanner] {
    try await withThrowingTaskGroup(of: [DiscoveredScanner]?.self) { group in
        group.addTask {
            var latest: [DiscoveredScanner] = []
            for try await list in ScannerDiscovery.scanners(filter: filter) { latest = list }
            return latest
        }
        group.addTask { try await Task.sleep(for: .seconds(3)); return nil }
        defer { group.cancelAll() }
        if let result = try await group.next() ?? nil { return result }
        group.cancelAll()
        return (try await group.next() ?? nil) ?? []
    }
}

func resolve(host: String?, scannerName: String?, usb: Bool = false, filter: ScannerDiscovery.ModelFilter = .supported) async throws -> Target {
    if usb {
        guard USBTransport.isScannerPresent() else { throw UsageError(description: ScannerConnection.noUSBMessage) }
        print("found a scanner on USB")
        return Target(usb: true)
    }
    if let scannerName {
        let matches = try await browse(filter: filter).filter { $0.name == scannerName }
        guard let scanner = matches.first, matches.count == 1 else {
            throw UsageError(description: "expected one matching scanner. Run discover or select it with --host")
        }
        return Target(host: nil, scanner: scanner)
    }
    if let host { return Target(host: host, scanner: nil) }
    guard let scanner = try await ScannerDiscovery.firstScanner(filter: filter) else {
        // a scanner that just woke up can take a while to advertise again: try the local /24 directly
        print("not found with Bonjour; probing the local network...")
        if let host = await SubnetProbe.scanLocalSubnet() {
            print("found a scanner by probing")
            return Target(host: host, scanner: nil)
        }
        throw UsageError(description: "no Epson ESC/I-2 scanner found on the network; is it on and on the same Wi-Fi? (or pass --host)")
    }
    print("found \(scanner.name)")
    return Target(host: nil, scanner: scanner)
}

/// Says so when the connected model hasn't been tested with this package.
func noteIfUntested(_ session: ScannerSession) async {
    if let notice = await session.model?.untestedNotice { print("note: \(notice)") }
}

func printFields(_ fields: ESCI2Fields) {
    for key in fields.keys {
        print("\(key): " + fields[key].map { "[" + $0.map(\.description).joined(separator: ", ") + "]" }.joined(separator: " "))
    }
}

/// Pipeline settings from the command line (ffscan's defaults otherwise). The metadata is checked here, so a
/// bad `--date` fails before scanning rather than on every print.
@MainActor func pipelineSettings() throws -> PrintPipelineSettings {
    var settings = PrintPipelineSettings()
    if flag("--no-crop") { settings.crop = false }
    if flag("--keep-blank-backs") { settings.skipBlankBacks = false }
    if flag("--enhance") { settings.enhancement = EnhancementOptions() }
    if flag("--no-rotate") { settings.autoRotate = false }
    if let duplicates = try option("--duplicates") {
        guard let parsed = DuplicateMode(rawValue: duplicates) else {
            throw UsageError(description: "--duplicates takes flag, skip or off")
        }
        settings.duplicates = parsed
    }
    var md = PhotoMetadata()
    if let v = try option("--album") { md.album = v }
    if let v = try option("--title") { md.title = v }
    if let v = try option("--description") { md.description = v }
    if let v = try option("--place") { md.place = v }
    if let v = try option("--date") { md.date = v }
    if let v = try option("--people") { md.people = PhotoMetadata.list(fromCommaSeparated: v) }
    if let v = try option("--tags") { md.tags = PhotoMetadata.list(fromCommaSeparated: v) }
    do {
        _ = try PhotoMetadata.write(md, to: RGBImage(width: 1, height: 1, fill: RGB(0, 0, 0)).jpegData())
    } catch PhotoMetadataError.invalidDate(let date) {
        throw UsageError(description: "--date takes YYYY, YYYY-MM or YYYY-MM-DD, not \(date)")
    }
    settings.metadata = md
    return settings
}

@MainActor func sideMode(default mode: SideMode) throws -> SideMode {
    var mode = mode
    if flag("--single-sided") { mode = .fast }
    if flag("--picture-only") { mode = .picture }
    if let sides = try option("--sides") {
        guard let parsed = SideMode(rawValue: sides) else { throw UsageError(description: "--sides takes picture, both, back or fast") }
        mode = parsed
    }
    return mode
}

/// "1 print", "2 prints".
func count(_ n: Int, _ noun: String) -> String { "\(n) \(noun)\(n == 1 ? "" : "s")" }

func summary(_ totals: PrintFolder.Totals) -> String {
    var line = "\(count(totals.prints, "print")): \(count(totals.picturesSaved, "picture")) and "
        + "\(count(totals.backsSaved, "back")) saved, \(count(totals.skipped, "side")) skipped"
    if totals.duplicates > 0 { line += ", \(count(totals.duplicates, "duplicate")) flagged" }
    if totals.failed > 0 { line += ", \(totals.failed) failed" }
    if totals.withheld > 0 { line += ", \(count(totals.withheld, "file")) not saved (serial number)" }
    return line
}

func describe(_ page: SpooledPage) -> String {
    String(format: "saved %@  side %@ %dx%d  %.1f MB  ", page.name, page.side.rawValue, page.width, page.height,
           Double(page.byteCount) / 1e6) + page.stats.summaryLine
}

@MainActor func run() async throws {
    let hostOption = try option("--host")
    let scannerName = try option("--scanner")
    let host = scannerName == nil ? hostOption ?? ProcessInfo.processInfo.environment["PHASTPHOTO_HOST"] : nil
    let usb = flag("--usb")
    guard [usb, hostOption != nil, scannerName != nil].filter({ $0 }).count <= 1 else {
        throw UsageError(description: "choose one of --usb, --host or --scanner")
    }
    guard let command = arguments.first else { throw UsageError(description: usage) }
    arguments.removeFirst()

    switch command {
    case "discover":
        let all = flag("--all")
        let details = flag("--details")
        print("browsing \(ScannerDiscovery.serviceType) for 3 s\(all ? " (all models)" : " (Epson ESC/I-2 models)")...")
        let found = try await browse(filter: all ? .all : .supported)
        if found.isEmpty { print("none found") }
        for scanner in found {
            let tested = scanner.knownModel.map { $0.isTested ? "" : " (untested)" } ?? " (not an ESC/I-2 model this package knows)"
            print("\(scanner.name)  model=\(scanner.model ?? "?")\(tested)  available=\(scanner.isAvailable.map(String.init) ?? "?")")
            if details, scanner.knownModel == .ff680w { try await printDiscoveryDetails(scanner) }
        }

    case "registration", "claim":
        let claiming = command == "claim"
        guard !usb, !claiming || scannerName != nil || hostOption != nil else {
            throw UsageError(description: "choose a Wi-Fi scanner explicitly with --scanner NAME or --host HOST to claim it")
        }
        let showIdentifiers = !claiming && flag("--show-identifiers")
        let replace = claiming && flag("--replace")
        let requested = claiming ? try option("--receiver") : nil
        guard arguments.isEmpty else { throw UsageError(description: usage) }
        let target = try await resolve(host: host, scannerName: scannerName, filter: .ff680w)
        let button = target.startButton(receiver: requested)
        let previous = try await button.startDestination()
        if claiming {
            if let previous, previous != button.receiverName, !replace {
                throw UsageError(description: "another receiver is registered. Check registration, then use --replace to transfer Wi-Fi Start")
            }
            try await button.claim(replacing: previous)
            UserDefaults.standard.set(button.receiverName, forKey: target.receiverKey)
            print("Wi-Fi Start registration verified. Run scan --on-start to listen.")
        } else {
            print("Wi-Fi Start: \(registrationStatus(previous, receiver: button.receiverName))")
            if showIdentifiers {
                print("Stored destination: \(previous ?? "(none)")")
                print("Local receiver: \(button.receiverName)")
            }
        }

    case "health":
        let showIdentifiers = flag("--show-identifiers")
        let maintenance = flag("--maintenance") || usb
        let community = try option("--community")
        guard arguments.isEmpty else { throw UsageError(description: usage) }
        if maintenance, community != nil { throw UsageError(description: "--community applies only to SNMP reads") }
        let route: ScannerConnection.Route
        if usb {
            route = try await ScannerConnection.route(for: .usb)
        } else {
            let target = try await resolve(host: host, scannerName: scannerName)
            if let scanner = target.scanner { route = .bonjour(scanner) }
            else if let host = target.host { route = .wifi(host: host) }
            else { throw ScannerError.notConnected }
        }
        let health: ScannerHealth
        do {
            health = try await route.readHealth(community: community ?? "public", viaMaintenance: maintenance)
        } catch ScannerError.timedOut where !maintenance {
            throw UsageError(description: "the scanner didn't answer SNMP: is it awake, and is SNMP on in its Web Config?")
        }
        if health.isEmpty { print("the scanner reported no health information") }
        for (key, value) in health.displayFields(showIdentifiers: showIdentifiers) { print("\(key): \(value)") }

    case "button":
        // --status: also ask STAT ten times a second and print its fields whenever they change, to see whether a
        // press shows there (`#PB `) and not on the interrupt endpoint. Implies --session.
        let pollStatus = flag("--status")
        let inSession = flag("--session") || pollStatus
        let seconds = try option("--seconds").map { text -> Int in
            guard let n = Int(text), n > 0 else { throw UsageError(description: "--seconds takes a whole number") }
            return n
        }
        if !usb {
            guard !inSession, arguments.isEmpty else {
                throw UsageError(description: "Wi-Fi button accepts --scanner or --host, and --seconds")
            }
            let target = try await resolve(host: host, scannerName: scannerName, filter: .ff680w)
            guard let network = target.makeTransport() as? NetworkTransport else { throw UsageError(description: usage) }
            let task = Task { try await WiFiScanButton(endpoint: network.endpoint).monitor { print($0) } }
            let timer = Task {
                if let seconds {
                    try await Task.sleep(for: .seconds(seconds))
                    task.cancel()
                }
            }
            defer { timer.cancel() }
            let result = await cancellingOnInterrupt(task)
            if !task.isCancelled { try result.get() }
            return
        }
        let transport = USBTransport()
        // --session: listen with the scanner in ESC/I-2 mode (after INFO), to see whether it reports the buttons only then
        let session = inSession ? ScannerSession(transport: transport) : nil
        if let session {
            try await session.open()
            _ = try await session.info()
            await noteIfUntested(session)
        } else {
            try await transport.open()
        }
        print("listening for the scanner's buttons on USB\(inSession ? ", in a session" : ""); press Start and Stop, "
              + (seconds.map { "ends after \($0) s" } ?? "Ctrl-C to end"))
        let listener = Task {
            for try await packet in transport.scanButtonPackets() {
                let bytes = packet.map { String(format: "%02X", $0) }.joined(separator: " ")
                print("\(bytes)  ->  \(ScanButtonEvent(packet: packet))")
            }
        }
        let poller = Task {
            guard pollStatus, let session else { return }
            var last = ""
            while !Task.isCancelled {
                if let status = try? await session.status() {
                    let now = "\(status.headerFields) | \(status.fields)"
                    if now != last { print("STAT: \(now)"); last = now }
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        if let seconds {
            try await Task.sleep(for: .seconds(seconds))
            listener.cancel()
        }
        let result = await listener.result
        poller.cancel()
        await poller.value
        if let session { await session.close() } else { await transport.close() }  // a session ends with FIN
        try result.get()

    case "info", "capa", "status":
        let showSerial = flag("--show-serial")
        let target = try await resolve(host: host, scannerName: scannerName, usb: usb)
        try await ScannerSession.withSession(transport: target.makeTransport()) { session in
            await noteIfUntested(session)
            switch command {
            case "info":
                for (key, value) in try await session.info().displayFields(showSerial: showSerial) { print("\(key): \(value)") }
            case "capa": printFields(try await session.capabilities())
            default:
                let status = try await session.status()
                print("\(status): \(status.friendlyMessage)")
            }
        }

    case "scan":
        var settings = try scanSettings(from: &arguments)
        let documents = settings.profile == .documents || settings.profile == .longDocuments
        let glass = settings.source == .glass
        let mode = try sideMode(default: glass ? .fast : .both)  // face down on the glass: side A is the picture
        guard !glass || mode == .fast else { throw UsageError(description: "--glass scans one side: leave out --sides") }
        settings = settings.with(sideMode: mode)
        let watch = flag("--watch")
        let onStart = flag("--on-start")
        guard !(onStart && watch) else { throw UsageError(description: "--on-start and --watch cannot be combined") }
        guard !(glass && (onStart || watch)) else { throw UsageError(description: "--glass scans once: leave out --on-start and --watch") }
        let out = URL(filePath: try option("--out") ?? "scans", directoryHint: .isDirectory)
        let process = flag("--process")
        let metadataSerial = flag("--metadata-serial")
        let metadata = flag("--metadata") || metadataSerial
        let processing: PrintPipelineSettings?
        if documents {
            guard mode == .both else { throw UsageError(description: "document presets require both sides") }
            guard !process else { throw UsageError(description: "document presets and --process cannot be combined") }
            processing = nil
        } else {
            let pipelineOptions = try pipelineSettings()
            guard process || pipelineOptions == PrintPipelineSettings() else {
                throw UsageError(description: "pipeline options need --process")
            }
            processing = process ? pipelineOptions : nil
        }
        if let unknown = arguments.first { throw UsageError(description: "unexpected scan argument: \(unknown)") }
        // Model and firmware come from the scanner's INFO: the scan's own session, or for --watch (which opens a session
        // per stack) one read before the watch starts.
        let provenance = metadata ? ScanProvenance(make: "Epson",
                                                   resolution: settings.resolution,
                                                   colorMode: String(describing: settings.colorMode),
                                                   software: "phastphoto") : nil
        let scannerInfo = OSAllocatedUnfairLock<ScannerInfo?>(initialState: nil)

        let target = try await resolve(host: host, scannerName: scannerName, usb: usb, filter: onStart ? .ff680w : .supported)
        if metadata, watch {
            if let info = try? await ScannerSession.withSession(transport: target.makeTransport(), { try await $0.info() }) {
                scannerInfo.withLock { $0 = info }
            } else {
                print("note: couldn't read the scanner's INFO before the watch, so the files carry no model or firmware"
                      + (metadataSerial ? " or serial number" : ""))
            }
        }
        let spool = StackedSpool(RawSpool(directory: processing == nil ? out : out.appending(path: "raw"),
                                         prefix: documents ? "document" : "scan", mode: mode,
                                         frontSide: documents ? .a : .b))
        let finalSettings = settings
        let finalMode = mode

        // With --process, every side goes to OUT/raw (picture mode's backs too: their writing is read) and a
        // separate task runs the pipeline, so the scan loop only ever writes a file.
        let queue = processing.map { pipelineSettings in
            ProcessingQueue(spool: spool, folder: PrintFolder(directory: out, mode: mode, settings: pipelineSettings,
                                                              stamp: spool.stamp, provenance: provenance,
                                                              keepSerialNumber: metadataSerial))
        }

        /// The page with its provenance written in (--metadata); never throws, so it can't stop the scan.
        @Sendable func stamped(_ page: ScannedPage) -> ScannedPage {
            ScanStamp.page(page, provenance: provenance, info: scannerInfo.withLock { $0 }, includeSerial: metadataSerial,
                           mode: finalMode, documents: documents)
        }

        @Sendable func handle(_ page: ScannedPage) throws {
            if let queue {
                print(describe(try queue.add(stamped(page))))
            } else {
                guard finalMode.keeps(finalMode.relabelled(page.side)) else { return }
                print(describe(try spool.write(stamped(page))))
            }
        }

        /// Waits for the pipeline to catch up after the scan (or watch) ends, however it ended.
        func finishProcessing() async {
            guard let queue else { return }
            if queue.queuedPages > 0 { print("processing the remaining prints...") }
            let totals = await queue.finish()
            guard totals.prints > 0 else { return }
            print(summary(totals))
            if totals.failed > 0 {
                print("\(count(totals.failed, "print")) failed; the raw scans are in \(out.appending(path: "raw").path)")
            }
            if totals.withheld > 0 {
                print("\(count(totals.withheld, "file")) not saved, since the scanner's serial number couldn't be removed; "
                    + "the raw scans are in \(out.appending(path: "raw").path)")
            }
            if totals.failed + totals.withheld > 0 { processingFailed = true }
        }

        if watch {
            let task = Task {
                try await ScannerWatch(settings: finalSettings, makeTransport: { target.makeTransport() }).run { event in
                    switch event {
                    case .waiting(let message): print("waiting for \(documents ? "documents" : "photos")... (\(message))")
                    case .unreachable(let message): print("scanner not reachable: \(message)")
                    case .stackStarted: print("scanning a stack")
                    case .page(let page): try handle(page)
                    case .stackFinished(let summary):
                        print("\(summary.pageCount) sides scanned")
                        if let queue { queue.endOfStack() } else { spool.endOfStack() }
                    }
                }
            }
            let result = await cancellingOnInterrupt(task)
            print("stopped")
            await finishProcessing()
            try result.get()
        } else {
            @Sendable func runScan(over transport: any ScannerTransport) async throws -> ScanSummary {
                let model: ScannerSession.ModelRequirement = onStart && !usb ? "FF-680W" : .listed
                return try await ScannerSession.withSession(transport: transport, requiredModel: model) { session in
                    await noteIfUntested(session)
                    if metadata {
                        let info = try await session.info()  // cached by open(): no extra exchange
                        scannerInfo.withLock { $0 = info }
                    }
                    return try await session.scan(finalSettings) { try handle($0) }
                }
            }
            let task = Task {
                let transport = target.makeTransport()
                if onStart, transport is NetworkTransport {
                    let key = "PhastPhoto.lastWiFiStartTransaction"
                    let last = (UserDefaults.standard.object(forKey: key) as? Int).flatMap(UInt16.init(exactly:))
                    return try await target.startButton().withStart(lastTransaction: last, onTransaction: {
                        UserDefaults.standard.set(Int($0), forKey: key)
                    }, onReady: {
                        print("waiting for Start on the scanner over Wi-Fi...")
                    }, scan: {
                        print("Start received; scanning a stack")
                        return try await runScan(over: $0)
                    })
                }
                if onStart, let buttonTransport = transport as? USBTransport {
                    try await buttonTransport.open()
                    print("waiting for Start on the scanner over USB... (press again if the first press wakes it)")
                    do {
                        try await buttonTransport.waitForStart()
                    } catch {
                        await buttonTransport.close()
                        throw error
                    }
                    print("Start received; scanning a stack")
                }
                return try await runScan(over: transport)
            }
            let summary: ScanSummary
            switch await cancellingOnInterrupt(task) {
            case .success(let result): summary = result
            case .failure(let error):
                await finishProcessing()  // the sides scanned before the error or Ctrl-C are still processed
                if task.isCancelled { print("stopped"); return }
                throw error
            }
            if !summary.blockSizeAccepted { print("note: the scanner rejected #BSZ; scanned with 64 KB blocks") }
            print("\(summary.pageCount) sides scanned")
            await finishProcessing()
        }

    case "process":
        let mode = try sideMode(default: .both)
        // Raws from scans with hardware crop (the default) are already cut to the paper. Older raws, or scans with
        // --no-hardware-crop, still have the backing: crop those in software.
        let softwareCrop = flag("--software-crop")
        // Raws stamped by `scan --metadata` always get their copies' size and side brought up to date; --metadata
        // also stamps raws that carry nothing. --metadata-serial keeps a serial the raws carry.
        let keepSerial = flag("--metadata-serial")
        let provenance = flag("--metadata") || keepSerial ? ScanProvenance(software: "phastphoto") : nil
        let out = URL(filePath: try option("--out") ?? "processed", directoryHint: .isDirectory)
        let settings = try pipelineSettings()
        if let unknown = arguments.first(where: { $0.hasPrefix("--") }) {
            throw UsageError(description: "unknown option \(unknown)\n\(usage)")
        }
        guard !arguments.isEmpty else { throw UsageError(description: "process needs raw scans (files or folders)\n\(usage)") }
        let (prints, ignored) = RawScanFiles.prints(in: try RawScanFiles.jpegs(at: arguments), mode: mode)
        arguments.removeAll()
        for (url, reason) in ignored { print("ignored \(url.lastPathComponent): \(reason)") }
        guard !prints.isEmpty else { throw UsageError(description: "no raw scans to process") }
        print("processing \(count(prints.count, "print")) (\(mode.rawValue) mode) into \(out.path)")
        let folder = PrintFolder(directory: out, mode: mode, settings: settings, stamp: RawSpool(directory: out).stamp,
                                 provenance: provenance, keepSerialNumber: keepSerial)
        for (index, item) in prints.enumerated() {
            do {
                for page in try RawScanFiles.pages(of: item, index: index, mode: mode, hardwareCropped: !softwareCrop) {
                    await folder.add(page)
                }
            } catch {
                await folder.recordFailure(describe(error))
            }
            await folder.endOfStack()
        }
        let totals = await folder.finish()
        print(summary(totals))
        if totals.failed + totals.withheld > 0 { processingFailed = true }

    default:
        throw UsageError(description: usage)
    }
    if !arguments.isEmpty { print("ignored: \(arguments.joined(separator: " "))") }
}

/// Runs `task` until it ends, cancelling it on Ctrl-C: a hard cancel, so the session sends `CAN` and then `FIN`
/// instead of the process dying mid-page. A kqueue signal source sees SIGINT even when it is ignored (as it is for a
/// background job started by a script). A second Ctrl-C, while processing catches up, quits at once.
func cancellingOnInterrupt<T: Sendable>(_ task: Task<T, any Error>) async -> Result<T, any Error> {
    signal(SIGINT, SIG_IGN)
    let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    interrupt.setEventHandler { task.cancel() }
    interrupt.resume()
    let result = await task.result
    interrupt.cancel()
    signal(SIGINT, SIG_DFL)
    return result
}

// one progress line at a time, also when piped to a file or `tee` (stdout is fully buffered then)
setvbuf(stdout, nil, _IOLBF, 0)

do {
    try await run()
    if processingFailed { exit(1) }
} catch {
    FileHandle.standardError.write(Data("error: \((error as? LocalizedError)?.errorDescription ?? String(describing: error))\n".utf8))
    exit(1)
}

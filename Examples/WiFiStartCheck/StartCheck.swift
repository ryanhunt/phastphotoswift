import SwiftUI
import ImageIO
import PhastPhotoProtocol
import PhastPhotoWiFi

@main struct StartCheck: App {
    var body: some Scene { WindowGroup { CheckView() } }
}

struct CheckView: View {
    @Environment(\.scenePhase) private var phase
    @State private var model = Check()
    @State private var confirm = false
    @State private var browse = UUID()

    var body: some View {
        NavigationStack {
            List {
                Section("FF-680W • unicast only") {
                    Text(model.status).font(.headline)
                    if let task = model.task {
                        Button("Cancel and release") { task.cancel() }
                    }
                }
                if let selected = model.selected {
                    Section(selected.name) {
                        LabeledContent("Saved receiver", value: model.destination ?? "Empty")
                        LabeledContent("This app", value: WiFiScanButton.localReceiverName)
                        if model.mine {
                            Button("Wait for Start • duplex") { model.listen() }
                        }
                        if model.canChange {
                            Button(model.mine ? "Restore previous receiver" : "Claim for test") { confirm = true }
                                .foregroundStyle(.orange)
                        }
                        Button("Read again") { model.inspect(selected) }
                        Button("Choose scanner") { model.selected = nil }
                    }.disabled(model.task != nil)
                } else {
                    Section("Choose a scanner to read its receiver") {
                        ForEach(model.devices, id: \.self) { device in
                            Button(device.name) { model.inspect(device) }
                        }
                        Button("Refresh") { browse = UUID() }
                    }.disabled(model.task != nil)
                }
                Section("Test log") {
                    ForEach(model.events.indices.reversed(), id: \.self) { index in
                        Text(model.events[index]).font(.footnote.monospaced())
                    }
                }
                Text("Keep this app open. Disconnect USB. Use spare sheets only. The app decodes both sides in memory and discards them. Restore the previous receiver before removing the app.")
                    .font(.footnote)
            }
            .navigationTitle("Wi-Fi Start")
            .task(id: browse) { await model.discover() }
            .onChange(of: phase) { _, value in
                if value == .background { model.task?.cancel() }
            }
            .confirmationDialog("Change the scanner’s saved receiver?", isPresented: $confirm, titleVisibility: .visible) {
                Button(model.mine ? "Restore previous receiver" : "Claim for this iPhone", role: .destructive) { model.change() }
            } message: {
                Text("Replace “\(model.destination ?? "Empty")” with “\(model.mine ? model.priorLabel : WiFiScanButton.localReceiverName)”. This persists until changed. Other computers may stop receiving Start.")
            }
        }
    }
}

@MainActor @Observable final class Check {
    var devices: [DiscoveredScanner] = []
    var selected: DiscoveredScanner?
    var destination: String?
    var status = "Looking for FF-680W…"
    var events: [String] = []
    var task: Task<Void, Never>?
    private var serial = ""
    private var prior: String?
    private let defaults = UserDefaults.standard
    private var key: String { "prior." + serial }
    private var hint: String { "hint." + serial }
    var mine: Bool { destination == WiFiScanButton.localReceiverName }
    var priorLabel: String { prior == "" ? "Empty" : prior ?? "Unknown" }
    var canChange: Bool {
        if mine { return prior != nil }
        guard prior == nil || prior == (destination ?? "") else { return false }
        guard let destination else { return true }
        return (1...15).contains(destination.utf8.count) && !destination.allSatisfy { $0 == " " }
            && !destination.contains("(") && !destination.contains(")")
    }

    func log(_ text: String) {
        events.append(text)
        status = text
        print("Check • \(text)")
    }

    func discover() async {
        devices = []
        do {
            for try await list in ScannerDiscovery.scanners(filter: .ff680w) {
                guard !Task.isCancelled else { return }
                devices = list
                if selected == nil, task == nil { log("FF-680W scanners found • \(list.count)") }
            }
        } catch { if !Task.isCancelled { log(error.localizedDescription) } }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        guard task == nil else { return }
        task = Task {
            defer { task = nil }
            do { try await operation() }
            catch { log(Task.isCancelled ? "Cancelled • listener released" : error.localizedDescription) }
        }
    }

    func inspect(_ scanner: DiscoveredScanner) {
        run { [self] in
            selected = nil
            log("Reading scanner identity")
            let info = try await ScannerSession.withSession(transport: NetworkTransport(endpoint: scanner.endpoint),
                                                            requiredModel: "FF-680W") { try await $0.info() }
            guard let id = info.serialNumber, !id.isEmpty else { throw WiFiStartRegistrationError.targetChanged }
            serial = id
            prior = defaults.string(forKey: key)
            log("Reading saved receiver")
            destination = try await WiFiScanButton(endpoint: scanner.endpoint, expectedSerialNumber: id).startDestination()
            selected = scanner
            log(mine ? "Registered to this app" : destination == nil ? "Receiver empty" : "Another receiver is saved")
            if !canChange { log("Registration left unchanged • no safe replacement") }
        }
    }

    func change() {
        guard let selected, canChange else { return }
        let button = WiFiScanButton(endpoint: selected.endpoint, expectedSerialNumber: serial)
        run { [self] in
            let restoring = mine
            if restoring, let prior {
                log("Checking ownership before restore")
                try await button.restore(previous: prior.isEmpty ? nil : prior)
            } else if !restoring {
                log("Checking receiver before claim")
                prior = destination ?? ""
                defaults.set(prior, forKey: key)
                try await button.claim(replacing: destination)
            }
            let current = try await button.startDestination()
            guard (current ?? "") == (restoring ? prior : button.receiverName) else {
                throw WiFiStartRegistrationError.unverified
            }
            destination = current
            if restoring {
                defaults.removeObject(forKey: key)
                prior = nil
            }
            log(restoring ? "Original receiver verified" : "Claim verified")
        }
    }

    func listen() {
        guard let selected, mine else { return }
        let button = WiFiScanButton(endpoint: selected.endpoint, expectedSerialNumber: serial)
        let hintKey = hint
        run { [self] in
            log("Checking unicast listener")
            let last = (defaults.object(forKey: hintKey) as? NSNumber)?.uint16Value
            let count = try await button.withStart(discovery: .unicastOnly, lastTransaction: last, onTransaction: { id in
                UserDefaults.standard.set(Int(id), forKey: hintKey)
            }, onReady: { [self] in
                Task { @MainActor in log("Ready • press Start once") }
            }) { [self] transport in
                await log("Start accepted • scanning")
                return try await ScannerSession.withSession(transport: transport, requiredModel: "FF-680W") { session in
                    try await session.scan(.documentDefaults) { page in
                        guard let source = CGImageSourceCreateWithData(page.jpeg as CFData, nil),
                              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
                              image.width == page.width, image.height == page.height else { throw CocoaError(.fileReadCorruptFile) }
                        await log("Sheet \(page.index + 1) • \(page.side.rawValue) decoded")
                    }.pageCount
                }
            }
            log("Released • \(count) sides")
        }
    }
}

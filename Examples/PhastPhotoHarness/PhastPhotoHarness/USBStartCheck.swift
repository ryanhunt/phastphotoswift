import PhastPhotoProtocol
import PhastPhotoScanner
import SwiftUI
import ImageIO

/// Foreground hardware check. Do not query INFO or the feeder before the interrupt read.
@MainActor
struct USBStartCheck: View {
    @Environment(\.scenePhase) private var phase
    @State private var check = StartCheck()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(check.status).font(.title2.bold())
                    if check.work != nil {
                        Button("Cancel and release", role: .cancel) { check.work?.cancel() }
                    } else {
                        Button("Refresh USB scanners") { check.refresh() }
                    }
                }
                ForEach(check.devices) { device in
                    Section("\(device.models.map(\.name).joined(separator: ", ")) • Attachment \(device.id)") {
                        Button("Listen for one Start without feeding") { check.run(device, .listen) }
                        Button("Wait for Start and scan one duplex batch") { check.run(device, .duplex) }
                        Button("Manual duplex scan now") { check.run(device, .manual) }
                    }.disabled(check.work != nil || device.startCapability == .unverified)
                }
                Section("Check log") {
                    ForEach(check.lines.reversed()) { line in
                        Text(line.text).font(.body.monospaced())
                    }
                }
                Text("Use only spare sheets. The scan check decodes each side in memory and discards it. No images are saved.")
                    .foregroundStyle(.secondary)
            }
            .navigationTitle("USB Start check")
            .onChange(of: phase) { _, value in
                if value != .active { check.work?.cancel() }
            }
            .onDisappear { check.work?.cancel() }
            .task {
                check.refresh()
                if check.devices.count == 1, let device = check.devices.first,
                   device.models == [.ff680w], CommandLine.arguments.contains("--listen-once") {
                    check.run(device, .listen)
                }
            }
        }
    }
}

@MainActor @Observable
private final class StartCheck {
    enum Mode { case listen, duplex, manual }
    var devices: [USBTransport.Attachment] = []
    var work: Task<Void, Never>?
    var lines: [LogLine] = []
    var status = "Checking USB…"

    func report(_ text: String) {
        status = text
        lines.append(LogLine(time: Date(), text: text))
        print("USB check • \(text)")
        Storage.append("\(Date.now.formatted(.iso8601)) \(text)", to: Storage.documents.appending(path: "start-check.txt"))
    }

    func refresh() {
        guard work == nil, let bundle = HarnessModel.driverBundleID else { return }
        devices = []
        do {
            devices = try USBTransport.attachedScanners(driverBundleID: bundle)
            report(devices.isEmpty ? "No attachment. Enable the driver and reconnect USB." : "USB attachments found • \(devices.count)")
        } catch { report(error.localizedDescription) }
    }

    func run(_ device: USBTransport.Attachment, _ mode: Mode) {
        guard work == nil, let model = device.models.first else { return }
        report(mode == .manual ? "Opening manual scan…" : "Arming interrupt read…")
        work = Task {
            defer { work = nil }
            do {
                if mode == .manual {
                    try await scan(USBTransport(attachment: device), model: model)
                } else {
                    try await device.withStart(onReady: { [self] in
                        Task { @MainActor in report(mode == .listen ? "Press Start once • no feed" : "Press Start once • duplex") }
                    }, onEvent: { [self] event in
                        Task { @MainActor in
                            switch event {
                            case .start: report("Received Start • 01 01 00 00 00 00 00 00")
                            case .stop: report("Received Stop")
                            case .unknown(let bytes): report("Unknown packet • \(bytes.count) bytes")
                            }
                        }
                    }) { [self] usb in
                        if mode == .duplex { try await scan(usb, model: model) }
                    }
                }
                report("Complete • USB released")
            } catch {
                report(Task.isCancelled ? "Cancelled • USB released" : "Check failed • \(error.localizedDescription)")
            }
        }
    }

    private func scan(_ usb: USBTransport, model: ScannerModel) async throws {
        report("Opening \(model.name) for duplex")
        let result = try await ScannerSession.withSession(transport: usb, requiredModel: .exactly(model.productName)) { session in
            try await session.scan(.documentDefaults) { [self] page in
                guard let source = CGImageSourceCreateWithData(page.jpeg as CFData, nil),
                      let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
                      image.width == page.width, image.height == page.height else {
                    throw CheckError.invalidImage
                }
                await report("Sheet \(page.index + 1) • \(page.side.rawValue) • \(page.width) × \(page.height) decoded")
            }
        }
        report("Sides received • \(result.pageCount)")
    }

    private enum CheckError: LocalizedError {
        case invalidImage
        var errorDescription: String? { "Could not decode a side at the reported size." }
    }
}

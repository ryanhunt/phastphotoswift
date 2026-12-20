import Foundation
import PhastPhotoProtocol

/// An ESC/I-2 session with a scanner: query it, and scan everything in the feeder.
///
/// It accepts the Epson ESC/I-2 scanners in ``ScannerModel/all`` (``ModelRequirement/listed``). Only the FastFoto
/// FF-680W has been tested; ``model`` says which one is connected, and ``ScannerModel/untestedNotice`` what to tell
/// people about the others.
///
/// ```swift
/// guard let scanner = try await ScannerDiscovery.firstScanner() else { return }
/// try await ScannerSession.withSession(transport: NetworkTransport(endpoint: scanner.endpoint)) { session in
///     print(try await session.info().productName ?? "?", try await session.status())
///     for try await page in session.pages(ScanSettings(resolution: 600)) {
///         try page.jpeg.write(to: folder.appending(path: "\(page.index)\(page.side.rawValue).jpg"))
///     }
/// }
/// ```
///
/// Open a new session for each stack of prints, so the scanner is free for other clients in between.
/// Always ``close()`` (or use ``withSession(transport:requiredModel:isolation:_:)``): a Wi-Fi session left
/// locked keeps other clients out until the scanner is switched off and on.
///
/// **One exchange at a time.** A command and its whole reply body stay together on the wire. While a scan
/// runs it owns the session: ``command(_:parameters:)``, ``status()`` and the other queries throw
/// ``ScannerError/sessionBusy``. ``close()`` cancels a running scan (`CAN `), waits for it to end, and only
/// then sends `FIN `.
///
/// **On iOS a scan needs the app in the foreground.** The scanner is driven by polling over a socket the
/// system suspends in the background; a print stopped mid-page jams the scanner. Keep the screen awake
/// while scanning and use ``stopAfterCurrentPrint()`` rather than a hard cancel when you can.
public actor ScannerSession {
    /// The model this package was tested with.
    @available(*, deprecated, message: "Use ScannerModel.ff680w.name; other ESC/I-2 models are listed in ScannerModel.all")
    public static let supportedModel = "FF-680W"

    /// Which scanners ``open()`` accepts, by the model `INFO` reports (`#PRD`). A string literal means
    /// ``exactly(_:)`` and `nil` means ``unchecked``, so `requiredModel: "FF-680W"` and `requiredModel: nil` read as before.
    public enum ModelRequirement: Hashable, Sendable, ExpressibleByStringLiteral, ExpressibleByNilLiteral {
        /// Any model in ``ScannerModel/all`` (the default). Only the FF-680W has been tested.
        case listed
        /// This `#PRD` only, such as `"FF-680W"`.
        case exactly(String)
        /// Skip model validation. A pinned Wi-Fi Start serial still requires `INFO`.
        case unchecked

        public init(stringLiteral value: String) { self = .exactly(value) }
        public init(nilLiteral: ()) { self = .unchecked }

        /// Whether a scanner reporting `productName` passes.
        public func accepts(_ productName: String?) -> Bool {
            switch self {
            case .listed: productName.map { !ScannerModel.reporting(productName: $0).isEmpty } ?? false
            case .exactly(let name): productName == name
            case .unchecked: true
            }
        }
    }

    public nonisolated let transport: any ScannerTransport
    /// How long a running scan may go without any data before it fails.
    public nonisolated let pollTimeout: Duration
    /// Which `INFO` `#PRD` the scanner must report after ``open()``.
    public nonisolated let requiredModel: ModelRequirement
    public private(set) var isOpen = false
    /// Whether a scan owns the session. Other commands throw ``ScannerError/sessionBusy`` meanwhile.
    public private(set) var isScanning = false

    private var cachedInfo: ScannerInfo?
    private var stopRequested = false
    private var abortRequested = false
    private var scanEndWaiters: [CheckedContinuation<Void, Never>] = []
    private var wireBusy = false
    private var wireWaiters: [CheckedContinuation<Void, Never>] = []

    public init(transport: any ScannerTransport, pollTimeout: Duration = .seconds(60),
                requiredModel: ModelRequirement = .listed) {
        self.transport = transport
        self.pollTimeout = pollTimeout
        self.requiredModel = requiredModel
    }

    /// Open a session, run `body`, and close the session whether or not `body` throws.
    ///
    /// ``close()`` waits for a scan still running (say, after breaking out of ``pages(_:)``), so the scanner
    /// always sees `CAN ` before `FIN `.
    @discardableResult
    public static func withSession<T>(
        transport: any ScannerTransport,
        requiredModel: ModelRequirement = .listed,
        isolation: isolated (any Actor)? = #isolation,
        _ body: (ScannerSession) async throws -> T
    ) async throws -> T {
        let session = ScannerSession(transport: transport, requiredModel: requiredModel)
        try await session.open()
        do {
            let result = try await body(session)
            await session.close()
            return result
        } catch {
            await session.close()
            throw error
        }
    }

    /// Connect, claim the scanner, switch it to ESC/I-2, and check its model against ``requiredModel`` (`INFO` `#PRD`;
    /// throws ``ScannerError/unsupportedModel(_:)`` and releases the scanner otherwise).
    public func open() async throws {
        guard !isOpen else { return }
        try await transport.open()
        do {
            try await enterControlMode()
            isOpen = true
            // DHCP may have reassigned the address while waiting for a press.
            #if canImport(Network)
            let startSerial = (transport as? NetworkTransport)?.startSerial
            #else
            let startSerial: String? = nil
            #endif
            if requiredModel != .unchecked || startSerial != nil {
                let info = ScannerInfo(fields: ESCI2Fields(parsing: try await exchange(.info).body))
                guard requiredModel.accepts(info.productName) else { throw ScannerError.unsupportedModel(info.productName) }
                #if canImport(Network)
                try WiFiScanButton.checkSerial(startSerial, actual: info.serialNumber)
                #endif
                cachedInfo = info
            }
        } catch {
            if isOpen { _ = try? await exchange(.finish) }
            isOpen = false
            await transport.close()
            throw error
        }
    }

    /// Leave ESC/I-2 mode and release the scanner. A running scan is cancelled first (`CAN `) and awaited.
    public func close() async {
        if isScanning {
            abortRequested = true
            await withCheckedContinuation { scanEndWaiters.append($0) }
        }
        if isOpen {
            _ = try? await exchange(.finish)
            isOpen = false
        }
        cachedInfo = nil
        await transport.close()
    }

    // MARK: - Commands

    private func enterControlMode() async throws {
        let ack = try await transport.transfer([ESCI2.enterCommandMode], replyLength: 1)
        guard ack == Data([ESCI2.acknowledge]) else { throw ScannerError.didNotEnterCommandMode }
    }

    /// Send a command (and parameter block); returns the reply header and the whole body.
    ///
    /// One exchange (header and whole body) is on the wire at a time: concurrent callers queue. While a scan
    /// is running this throws ``ScannerError/sessionBusy``.
    public func command(_ command: ESCI2Command, parameters: Data = Data()) async throws -> (header: ESCI2ReplyHeader, body: Data) {
        guard !isScanning else { throw ScannerError.sessionBusy }
        return try await exchange(command, parameters: parameters, allowDuringScan: false)
    }

    /// The scanner never sends more than was asked for, so the 64-byte header comes first and the body is
    /// pulled with further reads. Holds the wire until the body is complete: another command in between
    /// would hit a scanner with an unread body (and a real one stops answering).
    private func exchange(
        _ command: ESCI2Command, parameters: Data = Data(), allowDuringScan: Bool = true
    ) async throws -> (header: ESCI2ReplyHeader, body: Data) {
        await acquireWire()
        defer { releaseWire() }
        if !allowDuringScan, isScanning { throw ScannerError.sessionBusy }  // a scan began while this waited
        guard isOpen else { throw ScannerError.notConnected }
        return try await exchangeOnWire(command, parameters: parameters)
    }

    /// Caller holds the wire until the entire transaction finishes, including mode changes.
    private func exchangeOnWire(_ command: ESCI2Command, parameters: Data = Data()) async throws
        -> (header: ESCI2ReplyHeader, body: Data) {
        let request = command.requestHeader(parameterLength: parameters.count)
        let raw = try await transport.transfer(parameters.isEmpty ? [request] : [request, parameters],
                                               replyLength: ESCI2.replyHeaderLength)
        let header = try ESCI2ReplyHeader(raw)
        var body = Data(capacity: header.bodyLength)
        while body.count < header.bodyLength {
            let chunk = try await transport.transfer([], replyLength: header.bodyLength - body.count)
            guard !chunk.isEmpty else { throw ScannerError.emptyReply }
            body.append(chunk)
        }
        return (header, body)
    }

    private func acquireWire() async {
        if !wireBusy {
            wireBusy = true
            return
        }
        await withCheckedContinuation { wireWaiters.append($0) }  // the wire passes straight to this waiter
    }

    private func releaseWire() {
        if wireWaiters.isEmpty {
            wireBusy = false
        } else {
            wireWaiters.removeFirst().resume()
        }
    }

    private static func status(from reply: (header: ESCI2ReplyHeader, body: Data)) -> ScannerStatus {
        ScannerStatus(fields: ESCI2Fields(parsing: reply.body), headerFields: reply.header.fields)
    }

    private func query(_ command: ESCI2Command) async throws -> ESCI2Fields {
        guard !isScanning else { throw ScannerError.sessionBusy }
        return ESCI2Fields(parsing: try await exchange(command, allowDuringScan: false).body)
    }

    /// The listed model connected, from the `INFO` read by ``open()``. `nil` before then, with
    /// ``ModelRequirement/unchecked``, or for a model not in ``ScannerModel/all``.
    public var model: ScannerModel? { cachedInfo?.model }

    /// The scanner's `INFO`; read once by ``open()`` unless ``requiredModel`` is ``ModelRequirement/unchecked``.
    public func info() async throws -> ScannerInfo {
        if let cachedInfo { return cachedInfo }
        return ScannerInfo(fields: try await query(.info))
    }

    /// Typed feeder limits from the control session. Raw CAPA is also available via capabilities().
    public func scannerCapabilities() async throws -> ScannerCapabilities {
        let info = try await info()
        return ScannerCapabilities(info: info, fields: try await capabilities())
    }

    public func capabilities() async throws -> ESCI2Fields { try await query(.capabilities) }

    /// Read lifetime sheet counts, roller wear and timers on an open FF-680W USB or Wi-Fi session.
    /// No settings are written. Control mode is restored before queued commands run.
    /// If recovery fails, the session closes. For lock-free Wi-Fi queries use ScannerHealthReader.
    public func maintenanceReport() async throws -> ScannerHealth {
        try await maintenance(change: nil)
    }

    /// Set the idle time before sleep. Returns the verified maintenance report.
    @discardableResult
    public func setSleepTimer(minutes: Int) async throws -> ScannerHealth {
        try await maintenance(change: .sleep(minutes))
    }

    /// Set the idle time before power-off. Zero disables automatic power-off when offered.
    @discardableResult
    public func setPowerOffTimer(minutes: Int) async throws -> ScannerHealth {
        try await maintenance(change: .powerOff(minutes))
    }

    /// Clear only the installed roller kit's usage after replacement. Pass the count the user
    /// confirmed from `rollerKit?.used`. A different current count prevents the write.
    /// This operation has only been tested with simulated scanners.
    @discardableResult
    public func resetRollerCounter(expectedCount: Int) async throws -> ScannerHealth {
        try await maintenance(change: .resetRoller(expectedCount: expectedCount))
    }

    private func maintenance(change: MaintenanceChange?) async throws -> ScannerHealth {
        guard !isScanning else { throw ScannerError.sessionBusy }
        await acquireWire()
        defer { releaseWire() }
        guard isOpen else { throw ScannerError.notConnected }
        guard !isScanning else { throw ScannerError.sessionBusy }
        guard let delay = transport.maintenanceModeDelay else { throw ScannerError.maintenanceUnavailable }
        try Task.checkCancellation()
        let control: ScannerInfo
        if let cachedInfo { control = cachedInfo }
        else { control = ScannerInfo(fields: try await readOnWire(.info)) }
        guard control.model == .ff680w else { throw ScannerError.maintenanceUnavailable }

        func finishMode() async throws {
            _ = try await readOnWire(.finish)
            // A cancelled caller must still allow the scanner to finish switching modes.
            if delay > .zero { await Task { try? await Task.sleep(for: delay) }.value }
        }

        let report: Result<ScannerHealth, Error>
        do {
            try await finishMode()
            let ack = try await transport.transfer([ESCI2.enterMaintenanceMode], replyLength: 1)
            if ack == Data([ESCI2.acknowledge]) {
                do {
                    report = .success(try await maintenanceOnWire(control: control, change: change))
                } catch {
                    report = .failure(error)
                }
                try await finishMode()
            } else {
                report = .failure(ScannerError.maintenanceUnavailable)
            }
            try await enterControlMode()
        } catch {
            isOpen = false
            cachedInfo = nil
            await transport.close()
            throw error
        }
        try Task.checkCancellation()
        return try report.get()
    }

    private func maintenanceOnWire(control: ScannerInfo, change: MaintenanceChange?) async throws -> ScannerHealth {
        let info = try await readOnWire(.info)
        let capabilities = try await readOnWire(.capabilities)
        func readReport() async throws -> ScannerHealth {
            let results = try await readOnWire(.results)
            return ScannerHealth(control: control, maintenanceInfo: info, capabilities: capabilities, results: results)
        }
        let current = try await readReport()
        guard let change, let block = try change.parameters(for: current) else { return current }
        try Task.checkCancellation()
        // Never replay a write after an uncertain result, particularly a counter reset.
        let reply = try await exchangeOnWire(.parameters, parameters: block)
        guard reply.header.command == ESCI2Command.parameters.rawValue, !reply.header.fields.contains("err"),
              reply.header.fields["par"] == [[.word("OK  ")]] else {
            throw ScannerMaintenanceError.rejected
        }
        let updated = try await readReport()
        try change.verify(updated, after: current)
        return updated
    }

    private func readOnWire(_ command: ESCI2Command) async throws -> ESCI2Fields {
        let reply = try await exchangeOnWire(command)
        guard reply.header.command == command.rawValue, !reply.header.fields.contains("err") else {
            throw ScannerError.maintenanceUnavailable
        }
        return ESCI2Fields(parsing: reply.body)
    }

    /// The scanner's `STAT`, with the reply header's `#nrd` (not ready) as well as the body's `#ERR`.
    public func status() async throws -> ScannerStatus {
        guard !isScanning else { throw ScannerError.sessionBusy }
        return Self.status(from: try await exchange(.status, allowDuringScan: false))
    }

    // MARK: - Scanning

    /// Feed every print in the tray, calling `onPage` for each side as it finishes.
    ///
    /// `onPage` runs inside the scan loop, and the scanner stalls while it runs: hand slow work (cropping,
    /// writing files, uploads) to another task. If `onPage` throws or the task is cancelled, the scan is
    /// cancelled on the scanner (`CAN `) and the error is rethrown; that is a hard cancel, and quitting
    /// mid-page can jam the scanner. To stop cleanly call ``stopAfterCurrentPrint()``.
    ///
    /// Throws ``ScannerError/sessionBusy`` if a scan is already running on this session, and
    /// ``ScannerError/noDocumentFeeder(_:)`` if `INFO` lists no feeder (an all-in-one with only a flatbed).
    ///
    /// ``ScanSettings/blockSize`` is lowered to the connected model's ``ScannerModel/maximumBlockSize``.
    @discardableResult
    public func scan(_ settings: ScanSettings, onPage: @Sendable (ScannedPage) async throws -> Void) async throws -> ScanSummary {
        guard isOpen else { throw ScannerError.notConnected }
        guard !isScanning else { throw ScannerError.sessionBusy }
        if settings.fastFotoColor, model != .ff680w {
            throw ScannerError.fastFotoRequiresFF680W
        }
        if let info = cachedInfo, !info.hasDocumentFeeder { throw ScannerError.noDocumentFeeder(info.productName) }
        var settings = settings
        if let limit = model?.maximumBlockSize, let size = settings.blockSize, size > limit { settings.blockSize = limit }
        isScanning = true
        stopRequested = false
        abortRequested = false
        defer { endScan() }

        try checkAbort()
        let limits: ScannerCapabilities?
        if let info = cachedInfo, info.model != .ff680w {
            let fields = ESCI2Fields(parsing: try await exchange(.capabilities).body)
            let capabilities = ScannerCapabilities(info: info, fields: fields)
            try capabilities.validate(settings)
            limits = capabilities
        } else {
            try settings.validate()
            limits = nil
        }
        try checkAbort()
        let status = Self.status(from: try await exchange(.status))
        guard status.isReady else { throw ScannerError.notReady(status) }

        var reply = try await exchange(.parameters, parameters: settings.parameterBlock(for: limits, includingBlockSize: true))
        let blockSizeAccepted = settings.blockSize != nil && reply.header.parametersAccepted
        if !reply.header.parametersAccepted, settings.blockSize != nil {
            // firmware that rejects #BSZ: scan with 64 KB blocks
            reply = try await exchange(.parameters, parameters: settings.parameterBlock(for: limits, includingBlockSize: false))
        }
        guard reply.header.parametersAccepted else { throw ScannerError.settingsRejected(reply.header.fields) }

        try checkAbort()
        _ = try await exchange(.startTransfer)
        do {
            let width = settings.acquisitionWidth(for: limits)
            let result = try await receivePages(duplex: settings.duplex, hardwareCrop: settings.hardwareCrop,
                                                acquisitionWidth: width, onPage: onPage)
            return ScanSummary(pageCount: result.delivered, blockSizeAccepted: blockSizeAccepted, stoppedEarly: result.stopped)
        } catch {
            _ = try? await exchange(.cancel)
            throw error
        }
    }

    /// Ask the running scan to stop once the print that is feeding has been delivered through the `#pen` of
    /// its last side, then send `CAN `. ``scan(_:onPage:)`` then returns normally with
    /// ``ScanSummary/stoppedEarly`` set. Returns whether a scan was running.
    ///
    /// Prefer this to cancelling the task: a print stopped mid-page jams the scanner (ffscan's own app only
    /// cancels between pages).
    @discardableResult
    public func stopAfterCurrentPrint() -> Bool {
        guard isScanning else { return false }
        stopRequested = true
        return true
    }

    /// Hard cancel: abandon the scan at the next poll and send `CAN ` (the same as cancelling the task).
    public func cancelScan() {
        if isScanning { abortRequested = true }
    }

    /// ``scan(_:onPage:)`` as a stream. Ending the iteration early cancels the scan; ``close()`` (and so
    /// ``withSession(transport:requiredModel:isolation:_:)``) then waits for it to send `CAN ` before `FIN `.
    public nonisolated func pages(_ settings: ScanSettings) -> AsyncThrowingStream<ScannedPage, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.scan(settings) { page in
                        if case .terminated = continuation.yield(page) { throw CancellationError() }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func checkAbort() throws {
        try Task.checkCancellation()
        if abortRequested { throw CancellationError() }
    }

    private func endScan() {
        isScanning = false
        stopRequested = false
        abortRequested = false
        let waiters = scanEndWaiters
        scanEndWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Poll `IMG ` until the transfer is finished. Never stop while it returns empty replies: stopping early
    /// aborts the page, the print still ejects, and the scanner then reports a jam.
    private func receivePages(
        duplex: Bool, hardwareCrop: Bool, acquisitionWidth: Int, onPage: @Sendable (ScannedPage) async throws -> Void
    ) async throws -> (delivered: Int, stopped: Bool) {
        let clock = ContinuousClock()
        var index = 0
        var delivered = 0
        var parts: [ScannedPage.Side: Data] = [:]
        var stats: [ScannedPage.Side: ScannedPage.TransferStats] = [:]
        var lastData = clock.now

        while true {
            try checkAbort()
            let start = clock.now
            let (header, block) = try await exchange(.image)
            let spent = start.duration(to: clock.now)
            if header.isInvalidCommand { return (delivered, false) }  // INVD: transfer finished

            let fields = header.fields
            let side: ScannedPage.Side = fields["typ"].contains([.word("IMGB")]) ? .b : .a
            parts[side, default: Data()].append(block)
            if block.isEmpty {
                stats[side, default: .init()].waiting += spent
            } else {
                stats[side, default: .init()].blocks += 1
                stats[side, default: .init()].bytes += block.count
                stats[side, default: .init()].largestBlock = max(stats[side]?.largestBlock ?? 0, block.count)
                stats[side, default: .init()].transferring += spent
            }
            if fields.contains("err") { throw ScannerError.scanFailed(fields) }

            if let end = fields.first("pen"), end.count >= 2,
               let width = end[0].integerValue, let height = end[1].integerValue {
                let jpeg = try JPEGHeight.replacing(in: parts.removeValue(forKey: side) ?? Data(), with: height)
                let page = ScannedPage(index: index, side: side, width: width, height: height, jpeg: jpeg,
                                       stats: stats.removeValue(forKey: side) ?? .init(),
                                       hardwareCropped: hardwareCrop && width < acquisitionWidth)
                try await onPage(page)
                delivered += 1
                let printComplete = side == .b || !duplex
                if printComplete { index += 1 }
                if fields.first("lft") == [.integer(0)], parts.isEmpty { return (delivered, false) }
                if stopRequested, printComplete, parts.isEmpty {
                    _ = try? await exchange(.cancel)  // between prints: the scanner is not mid-page
                    return (delivered, true)
                }
            }

            if !block.isEmpty || fields.contains("pst") || fields.contains("pen") {
                lastData = clock.now
            } else if lastData.duration(to: clock.now) > pollTimeout {
                throw ScannerError.noData(pollTimeout)
            } else {
                try await Task.sleep(for: transport.pollInterval)  // print still feeding, or block not encoded yet
            }
        }
    }
}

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
/// **One opening and one closing at a time.** Overlapping ``open()`` calls share one attempt and its result, and
/// overlapping ``close()`` calls one release. Until the scanner has passed its checks ``isOpen`` is false and
/// everything else throws ``ScannerError/sessionBusy``; once a close begins, it throws ``ScannerError/notConnected``.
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
    /// Whether the scanner is connected, has passed its checks and is not being closed.
    public var isOpen: Bool { state == .ready || state == .scanning }
    /// Whether a scan owns the session. Other commands throw ``ScannerError/sessionBusy`` meanwhile.
    public var isScanning: Bool { state == .scanning || state == .closing(scanRunning: true) }

    private enum State: Equatable {
        case closed
        /// One attempt (``runOpening()``) connects and checks the scanner; every ``open()`` meanwhile waits for it.
        case opening
        case ready
        case scanning
        /// Nothing new starts, and one caller releases the scanner; an ``open()`` waits until it has. A connection
        /// that failed goes through here too. `scanRunning` until the scan being closed has sent its `CAN `.
        case closing(scanRunning: Bool)
    }

    private var state = State.closed
    /// The scanner took `FS X`, so it is owed a `FIN ` before the transport closes.
    private var finishOwed = false
    /// A scan has run in this ESC/I-2 mode, and the model needs a fresh one before the next (``restartAfterScan()``).
    private var restartOwed = false
    /// The page on the glass has arrived whole, so there is nothing left to cancel.
    private var glassTransferEnded = false
    /// Between tries while `INFO` answers `#nrdBUSY`.
    private var busyRetryDelay = Duration.seconds(2)
    private var openTask: Task<Void, Never>?
    private var openers: [Int: CheckedContinuation<Void, Error>] = [:]
    private var nextOpener = 0
    /// Calls waiting for a close that is under way.
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []

    private var cachedInfo: ScannerInfo?
    private var stopRequested = false
    private var abortRequested = false
    private var scanEndWaiter: CheckedContinuation<Void, Never>?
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

    // MARK: - Opening and closing

    /// Connect, claim the scanner, switch it to ESC/I-2, and check its model against ``requiredModel`` (`INFO` `#PRD`;
    /// throws ``ScannerError/unsupportedModel(_:)`` and releases the scanner otherwise).
    ///
    /// Calls that overlap share one attempt and get the same result, error included. Cancelling one of them ends its
    /// wait and leaves the attempt to the others. When the last has been cancelled the attempt is given up, and that
    /// call throws `CancellationError` once the scanner is free again. ``close()`` gives it up for all of them.
    /// An open that arrives while the session is closing waits, then connects afresh.
    public func open() async throws {
        while true {
            switch state {
            case .ready, .scanning:
                return
            case .closing:
                await closeEnded()
            case .closed, .opening:
                try Task.checkCancellation()
                return try await joinOpening()
            }
        }
    }

    /// Wait for the attempt at opening, starting it if there is none.
    private func joinOpening() async throws {
        let id = nextOpener
        nextOpener += 1
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                openers[id] = continuation
                guard openTask == nil else { return }
                state = .opening
                // The session's own task: cancelling the call that started it must not end it for the others.
                openTask = Task { await self.runOpening() }
            }
        } onCancel: {
            Task { await self.openerCancelled(id) }
        }
    }

    private func openerCancelled(_ id: Int) {
        guard let opener = openers[id] else { return }  // it has its answer already
        if openers.count > 1 {
            openers[id] = nil
            opener.resume(throwing: CancellationError())
        } else {
            abandonOpening()  // the last one waits until the attempt has let go of the scanner
        }
    }

    /// The attempt stops at its next step, releases what it took and answers its callers with a `CancellationError`.
    private func abandonOpening() {
        if state == .opening { beginClosing() }
        openTask?.cancel()
    }

    private func runOpening() async {
        var failure: Error?
        do {
            try await transport.open()
            do {
                let info = try await checkScanner()
                cachedInfo = info
                state = .ready
            } catch {
                failure = openingFailure(error)
                beginClosing()
                await release()
            }
        } catch {
            failure = openingFailure(error)
        }
        openTask = nil
        if failure != nil { endClosing() }
        let waiting = openers.values
        openers = [:]
        for opener in waiting {
            if let failure { opener.resume(throwing: failure) } else { opener.resume() }
        }
    }

    /// Whatever a transport throws when it is interrupted, an attempt that was given up was cancelled.
    private func openingFailure(_ error: Error) -> Error { state == .opening ? error : CancellationError() }

    /// Enter ESC/I-2 and check that this is the scanner that was asked for. Returns its `INFO`, if that was needed.
    private func checkScanner() async throws -> ScannerInfo? {
        func checkNotAbandoned() throws { if state != .opening { throw CancellationError() } }

        try checkNotAbandoned()
        try await enterControlMode()
        finishOwed = true
        restartOwed = false
        try checkNotAbandoned()
        // DHCP may have reassigned the address while waiting for a press.
        #if canImport(Network)
        let startSerial = (transport as? NetworkTransport)?.startSerial
        #else
        let startSerial: String? = nil
        #endif
        guard requiredModel != .unchecked || startSerial != nil else { return nil }
        var reply = try await exchange(.info)
        // A scanner that is waking or restarting says #nrdBUSY and may leave out its model. SANE asks four times too.
        for _ in 0 ..< 3 where reply.header.fields.first("nrd") == [.word("BUSY")]
            && !ESCI2Fields(parsing: reply.body).contains("PRD") {
            try await Task.sleep(for: busyRetryDelay)
            try checkNotAbandoned()
            reply = try await exchange(.info)
        }
        let info = ScannerInfo(fields: ESCI2Fields(parsing: reply.body))
        try checkNotAbandoned()
        guard requiredModel.accepts(info.productName) else { throw ScannerError.unsupportedModel(info.productName) }
        #if canImport(Network)
        try WiFiScanButton.checkSerial(startSerial, actual: info.serialNumber)
        #endif
        return info
    }

    /// Leave ESC/I-2 mode and release the scanner. A running scan is cancelled first (`CAN `) and awaited, and an
    /// ``open()`` still under way is given up. Returns once the scanner is free, also when another call is
    /// closing the session already.
    ///
    /// Never await this in a scan's `onPage` handler: it waits for the scan, and the scan for the handler. Call
    /// ``stopAfterCurrentPrint()`` there instead.
    public func close() async {
        switch state {
        case .closing:
            return await closeEnded()
        case .opening:
            abandonOpening()
            return await closeEnded()
        case .scanning:
            abortRequested = true
            beginClosing(scanRunning: true)
            await withCheckedContinuation { scanEndWaiter = $0 }
        case .ready, .closed:  // closed: the transport may still have been opened by hand
            beginClosing()
        }
        await release()
        endClosing()
    }

    /// From here on nothing new starts and ``release()`` is the caller's to do, followed by ``endClosing()``.
    private func beginClosing(scanRunning: Bool = false) {
        state = .closing(scanRunning: scanRunning)
        cachedInfo = nil
    }

    /// Say `FIN `, if the scanner is owed one, and release the transport. The exchange on the wire finishes first;
    /// the ones queued behind it find the session closing.
    private func release() async {
        await acquireWire()
        if finishOwed {
            finishOwed = false
            _ = try? await exchangeOnWire(.finish)
        }
        releaseWire()
        await transport.close()
    }

    private func endClosing() {
        state = .closed
        let waiting = closeWaiters
        closeWaiters = []
        for waiter in waiting { waiter.resume() }
    }

    private func closeEnded() async {
        await withCheckedContinuation { closeWaiters.append($0) }
    }

    // For tests: what is waiting, so that they can overlap calls without sleeping and hoping.
    func setBusyRetryDelay(_ delay: Duration) { busyRetryDelay = delay }
    var openCallers: Int { openers.count }
    var closeCallers: Int { closeWaiters.count }
    var queuedExchanges: Int { wireWaiters.count }
    var isEnding: Bool { state == .closing(scanRunning: false) || state == .closing(scanRunning: true) }

    // MARK: - Commands

    private func enterControlMode() async throws {
        let ack = try await transport.transfer([ESCI2.enterCommandMode], replyLength: 1)
        guard ack == Data([ESCI2.acknowledge]) else { throw ScannerError.didNotEnterCommandMode }
    }

    /// Throws unless the session is free for a query, a scan or maintenance.
    private func requireReady() throws {
        switch state {
        case .ready: return
        case .opening, .scanning: throw ScannerError.sessionBusy
        case .closed, .closing: throw ScannerError.notConnected
        }
    }

    /// Send a command (and parameter block); returns the reply header and the whole body.
    ///
    /// One exchange (header and whole body) is on the wire at a time: concurrent callers queue. While the session is
    /// opening or a scan is running this throws ``ScannerError/sessionBusy``.
    public func command(_ command: ESCI2Command, parameters: Data = Data()) async throws -> (header: ESCI2ReplyHeader, body: Data) {
        try requireReady()
        if restartOwed { try await restartAfterScan() }
        return try await exchange(command, parameters: parameters, isQuery: true)
    }

    /// Leave ESC/I-2 mode and enter it again, keeping the connection and its lock. After a scan the ES-60W goes on
    /// reporting an empty feeder until this is done, whatever is loaded (SANE issue 841, which does the same for every
    /// feeder). Not sent to the FF-680W, which doesn't need it.
    private func restartAfterScan() async throws {
        await acquireWire()
        defer { releaseWire() }
        try requireReady()  // a scan or a close began while this waited
        guard restartOwed else { return }  // another caller did it
        do {
            _ = try await exchangeOnWire(.finish)
            finishOwed = false
            // A cancelled caller must still allow the scanner to finish switching modes.
            if let delay = transport.maintenanceModeDelay, delay > .zero {
                await Task { try? await Task.sleep(for: delay) }.value
            }
            try await enterControlMode()
            finishOwed = true
            restartOwed = false
        } catch {
            finishOwed = false  // which mode the scanner is in is unknown: send it nothing more
            if state == .ready {
                beginClosing()
                await transport.close()
                endClosing()
            }
            throw error
        }
    }

    /// The scanner never sends more than was asked for, so the 64-byte header comes first and the body is
    /// pulled with further reads. Holds the wire until the body is complete: another command in between
    /// would hit a scanner with an unread body (and a real one stops answering). Whoever owns the session (the attempt at
    /// opening it, or its scan) may exchange at any time; a query only while nobody does.
    private func exchange(
        _ command: ESCI2Command, parameters: Data = Data(), isQuery: Bool = false
    ) async throws -> (header: ESCI2ReplyHeader, body: Data) {
        await acquireWire()
        defer { releaseWire() }
        if isQuery { try requireReady() }  // a scan or a close began while this waited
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
        ESCI2Fields(parsing: try await self.command(command).body)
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
        try requireReady()
        await acquireWire()
        defer { releaseWire() }
        try requireReady()  // a scan or a close began while this waited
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
            finishOwed = false  // which mode the scanner is in is unknown: send it nothing more
            // Otherwise a close is waiting for the wire, and releases the transport when it gets it.
            if state == .ready {
                beginClosing()
                await transport.close()
                endClosing()
            }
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
        Self.status(from: try await command(.status))
    }

    // MARK: - Scanning

    /// Feed every print in the tray, calling `onPage` for each side as it finishes. With ``ScanSettings/glass``, scan
    /// the one page on the flatbed (side A) instead; call it again for the next page.
    ///
    /// `onPage` runs inside the scan loop, and the scanner stalls while it runs: hand slow work (cropping,
    /// writing files, uploads) to another task. If `onPage` throws or the task is cancelled, the scan is
    /// cancelled on the scanner (`CAN `) and the error is rethrown; that is a hard cancel, and quitting
    /// mid-page can jam the scanner. To stop cleanly call ``stopAfterCurrentPrint()``.
    ///
    /// Throws ``ScannerError/sessionBusy`` if the session is still opening or already scanning, and
    /// ``ScannerError/noDocumentFeeder(_:)`` or ``ScannerError/noGlass(_:)`` if `INFO` doesn't list the source asked for.
    ///
    /// ``ScanSettings/blockSize`` is lowered to the connected model's ``ScannerModel/maximumBlockSize``.
    @discardableResult
    public func scan(_ settings: ScanSettings, onPage: @Sendable (ScannedPage) async throws -> Void) async throws -> ScanSummary {
        try requireReady()
        if settings.fastFotoColor, model != .ff680w {
            throw ScannerError.fastFotoRequiresFF680W
        }
        let onGlass = settings.source == .glass
        if let info = cachedInfo { try Self.requireSource(settings.source, in: info) }
        if restartOwed {
            try await restartAfterScan()
            try requireReady()
        }
        var settings = settings
        if let limit = model?.maximumBlockSize, let size = settings.blockSize, size > limit { settings.blockSize = limit }
        state = .scanning
        stopRequested = false
        abortRequested = false
        defer { endScan() }

        try checkAbort()
        let limits: ScannerCapabilities?
        var info = cachedInfo
        if onGlass, info == nil {  // ModelRequirement.unchecked: the glass's size is still needed
            let read = ScannerInfo(fields: ESCI2Fields(parsing: try await exchange(.info).body))
            try Self.requireSource(.glass, in: read)
            info = read
        }
        if let info, info.model != .ff680w {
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
        guard status.isReady(for: settings.source) else { throw ScannerError.notReady(status) }

        var reply = try await exchange(.parameters, parameters: settings.parameterBlock(for: limits, includingBlockSize: true))
        let blockSizeAccepted = settings.blockSize != nil && reply.header.parametersAccepted
        if !reply.header.parametersAccepted, settings.blockSize != nil {
            // firmware that rejects #BSZ: scan with 64 KB blocks
            reply = try await exchange(.parameters, parameters: settings.parameterBlock(for: limits, includingBlockSize: false))
        }
        guard reply.header.parametersAccepted else { throw ScannerError.settingsRejected(reply.header.fields) }

        try checkAbort()
        if !onGlass, let info = cachedInfo, info.model != .ff680w { restartOwed = true }
        glassTransferEnded = false
        _ = try await exchange(.startTransfer)
        do {
            let width = settings.acquisitionWidth(for: limits)
            let result = try await receivePages(from: settings.source, duplex: settings.duplex, hardwareCrop: settings.hardwareCrop,
                                                acquisitionWidth: width, onPage: onPage)
            return ScanSummary(pageCount: result.delivered, blockSizeAccepted: blockSizeAccepted, stoppedEarly: result.stopped)
        } catch {
            if !glassTransferEnded { _ = try? await exchange(.cancel) }
            throw error
        }
    }

    private static func requireSource(_ source: ScanSettings.Source, in info: ScannerInfo) throws {
        switch source {
        case .feeder: if !info.hasDocumentFeeder { throw ScannerError.noDocumentFeeder(info.productName) }
        case .glass: if !info.hasGlass { throw ScannerError.noGlass(info.productName) }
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
        state = state == .scanning ? .ready : .closing(scanRunning: false)
        stopRequested = false
        abortRequested = false
        scanEndWaiter?.resume()
        scanEndWaiter = nil
    }

    /// Poll `IMG ` until the transfer is finished. Never stop while it returns empty replies: stopping early
    /// aborts the page, the print still ejects, and the scanner then reports a jam.
    ///
    /// The glass holds one page, so its `#pen` ends the transfer: SANE asks for nothing more after it, and starts the
    /// next page with a new `PARA`.
    private func receivePages(
        from source: ScanSettings.Source, duplex: Bool, hardwareCrop: Bool, acquisitionWidth: Int, onPage: @Sendable (ScannedPage) async throws -> Void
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
            if fields["atn"].contains([.word("CAN ")]) { throw ScannerError.cancelledOnScanner }
            if fields.contains("err") { throw ScannerError.scanFailed(fields) }

            if let end = fields.first("pen"), end.count >= 2,
               let width = end[0].integerValue, let height = end[1].integerValue {
                let jpeg = try JPEGHeight.replacing(in: parts.removeValue(forKey: side) ?? Data(), with: height)
                let page = ScannedPage(index: index, side: side, width: width, height: height, jpeg: jpeg,
                                       stats: stats.removeValue(forKey: side) ?? .init(),
                                       hardwareCropped: hardwareCrop && width < acquisitionWidth)
                if source == .glass { glassTransferEnded = true }
                try await onPage(page)
                delivered += 1
                if source == .glass { return (delivered, false) }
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

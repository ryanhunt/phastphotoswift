# PhastPhoto 0.5.11 · iPhone and iPad document scanning

Implement manual scanning and **physical Start for one selected Epson FastFoto FF-680W** in the existing iOS 18+ app. Support Wi-Fi on iPhone and iPad, plus USB on M-series iPads with the embedded driver. Route all three entry points into the same document review, OCR, PDF and save workflow. Keep manual scanning available when Start is unavailable.

The app must be open and active. A press starts one feeder batch. It cannot launch the app or wake a suspended listener. **Favouriting a scanner only saves a local selection.** Changing the scanner’s Wi-Fi receiver requires a separate, confirmed action.

### What was verified

| Transport | Physical test with 0.5.11 | Result |
|---|---|---|
| Wi-Fi | iPhone 15 Pro Max, iOS 27.3, ordinary Local Network permission | Two Start jobs, two sheets then one. Six sides decoded. Both jobs acknowledged ScanEnd. Cancel, re-arm and restoration of the original nonempty receiver passed. |
| USB | M1 iPad Pro, iPadOS 27.3, driver build 24 | Start arrived before bulk commands. One press scanned two duplex sheets, four sides decoded. Cancellation, unplug while waiting, stale attachment rejection, reconnect and manual takeover passed. |

The package was built for iOS 18. The physical runs above used OS 27.3. Two-Epson targeting was tested with doubles. Physical Stop during acquisition and clearing an originally empty receiver remain unverified. These checks cover the package and test apps. Repeat the acceptance checks in the shipping app.

[Release and hardware results](https://github.com/ryanhunt/phastphotoswift/releases/tag/0.5.11) · [Developer guide](https://github.com/ryanhunt/phastphotoswift/blob/0.5.11/docs/DEVELOPER-GUIDE.md#foreground-start-on-ios-18-and-ipados-18) · [Package manifest](https://github.com/ryanhunt/phastphotoswift/blob/0.5.11/Package.swift)

## 1. Choose products by target

Use Swift 6 concurrency rules. Resolve 0.5.11 for the first integration and keep the app’s existing deployment target. The following range permits later 0.5.x patches.

```swift
.package(
    url: "https://github.com/ryanhunt/phastphotoswift.git",
    .upToNextMinor(from: "0.5.11")
)
```

**Wi-Fi-only target** — add these products and import `PhastPhotoWiFi` and `PhastPhotoProtocol`. Keep this target free of USB sources, `PhastPhotoScanner`, `CPhastPhotoDriverKit`, IOKit, driver extensions and USB entitlements.

```swift
.product(name: "PhastPhotoWiFi", package: "phastphotoswift"),
.product(name: "PhastPhotoProtocol", package: "phastphotoswift")
```

**USB-enabled target** — use these products instead. Import `PhastPhotoScanner` and `PhastPhotoProtocol`. The scanner product re-exports the Wi-Fi API. Embed the driver separately as described in section 5. A universal target linking this product includes USB dependencies even if the USB controls are hidden on iPhone. Keep USB-specific code in the USB-enabled target or module.

```swift
.product(name: "PhastPhotoScanner", package: "phastphotoswift"),
.product(name: "PhastPhotoProtocol", package: "phastphotoswift")
```

## 2. Wi-Fi access

Add these entries to the app’s Info.plist or equivalent generated configuration. Preserve existing Bonjour services.

```xml
<key>NSLocalNetworkUsageDescription</key>
<string>Find document scanners, receive Start presses and scan documents on your local network.</string>
<key>NSBonjourServices</key>
<array>
    <string>_scanner._tcp</string>
</array>
```

- Browse when the user requests scanner access. Handle `DiscoveryError.localNetworkDenied` with an Open Settings action. Distinguish denial, no results, an offline target and network failure.
- Use `.unicastOnly`, the iOS default. It creates no multicast group and needs no multicast entitlement. Only the optional `.multicastAndUnicast` mode needs Apple’s [multicast entitlement](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy) on iOS.
- Keep the phone and scanner on the same reachable IPv4 LAN. Disconnect USB for Wi-Fi Start because the FF-680W gives USB priority. Allow SNMP on UDP 161, replies to scanner UDP 2968, incoming TCP 2968 and scanner TCP 1865. The unicast watcher needs the scanner’s public SNMP UDP table. If blocked, offer manual Wi-Fi scanning.

## 3. Scanner discovery and selection

Implement a scanner picker using the continuous Bonjour discovery API.

```swift
@MainActor
func browse(update: ([DiscoveredScanner]) -> Void) async throws {
    for try await scanners in ScannerDiscovery.scanners() {
        update(scanners)
    }
}
```

For Wi-Fi, support live scanner appearance and disappearance, multiple scanners, refresh and retry, and scanner availability and busy states. Remember the selected scanner across launches and reconnect after DHCP address changes. Allow manual IP address or hostname entry when Bonjour is unavailable.

Use `DiscoveredScanner.remembered` and the Codable `RememberedScanner` model for persistence.

```swift
let scanner = try await ScannerDiscovery.locate(
    remembered: savedScanner,
    timeout: .seconds(5)
)
```

Pass a real saved selection. A nil input chooses the first scanner. Treat a nil result as a missing scanner. After unwrapping the result, connect directly to its Bonjour endpoint for a manual scan.

```swift
let transport = NetworkTransport(endpoint: scanner.endpoint)
```

For manual connections, use the supplied host.

```swift
let transport = NetworkTransport(host: host)
```

Never silently substitute a different scanner when a remembered scanner is unavailable.

### Decide whether to offer physical Start

Read `scanner.knownModel?.startCapability(over: .wifi)` or `model.startCapability(over: .usb)`. For a live USB service use `attachment.startCapability`. These values describe model evidence. Separately check current identity, permissions, registration or driver availability, and readiness.

| Model | Wi-Fi | USB | App behaviour |
|---|---|---|---|
| FF-680W | `.registeredWiFi` | `.usbInterrupt` | Offer Start on the selected, eligible transport. |
| FF-640 | `.unavailable` | `.experimentalUSB` | USB only. Keep Start experimental until its descriptor and packet are verified. |
| Other listed models | `.unverified` | `.unverified` | Do not advertise Start. Keep model validation for manual scans. |

## 4. Wi-Fi Start and receiver ownership

### Identify the scanner and inspect the slot

Resolve the user’s selection again on reconnect. During initial setup, read `try await session.info().serialNumber` in a short `ScannerSession.withSession` using the selected endpoint and `requiredModel: "FF-680W"`. Close that session before arming. Keep the nonempty serial privately with the selection. Never silently replace it on reconnect. On missing, ambiguous or changed identity, stop and ask the user to identify the scanner again. Do not log serials, network identifiers, receiver names or document contents.

The following setup fragment assumes a fresh `DiscoveredScanner` and the saved nonempty serial. For a manual address, use the endpoint of `NetworkTransport(host: host)` with the same identity check.

```swift
let button = WiFiScanButton(
    endpoint: scanner.endpoint,
    expectedSerialNumber: serial
)
let previous = try await button.startDestination()
let alreadyOurs = previous == button.receiverName
```

`scanner.startDestination()` also reads the slot without taking a scan lock. The serial-pinned button above briefly checks INFO. Neither call writes registration. The default `WiFiScanButton.localReceiverName` is stable for this app installation. If managing a custom `receiverName:`, reuse the same unique 1–15 printable ASCII bytes, excluding parentheses and all-space names. Never impersonate another receiver.

### Keep selection, claim and restore separate

The FF-680W stores **one persistent receiver**. Listening temporarily without a write works when the slot already matches this app. No bypass is verified for an empty slot or another receiver.

| Read result | Action |
|---|---|
| Matches this app | Allow listening. Do not claim again or replace the saved restoration record. |
| `nil` | The slot is empty. Offer explicit registration. Warn that later clearing is unverified. |
| Different name | Show the exact receiver and explain that replacing it diverts future Start presses. Offer **Keep existing** or **Claim for this device**. |
| Read fails | Treat ownership as unknown. Disable writes, offer retry and keep manual scanning available. |

1. **Claim only after confirmation.** Save the exact value shown to the user, including case, punctuation and spaces, privately per scanner before writing. Distinguish a known empty slot from a missing backup. Keep the app’s receiver name with the record. If a previous name cannot be restored under the package’s name rules, leave it alone.
2. From that action call `try await button.claim(replacing: previous)`. A nil expected value allows an empty slot or an existing match. Never refresh the expected value and retry a replacement without new consent. Confirm with a fresh read. Keep the backup across app restarts and uncertain results.
3. **Restore only on explicit request.** When the app still owns the slot, call `try await button.restore(previous: savedPrevious)` on the same pinned scanner. Passing nil requests unregistration only when the original slot was known empty. Read back the exact prior value before removing the backup. If ownership changed, leave the new receiver alone.
4. **Never write on star, discovery, reconnect, arm, cancellation, scan completion, backgrounding or cleanup.** The library compares, verifies the device, compares again, writes once and checks readback. SNMP v1 cannot guarantee an atomic compare-and-set. Coordinate changes with other users. On `.destinationChanged`, `.targetChanged`, `.notRegistered` or `.unverified`, stop, read again and show the conflict or uncertainty. A timeout can follow a successful write.

### Arm one Wi-Fi batch

Use the shared `acquire` function in section 6. Pass the **supplied transport** through to the session. This preserves the pinned identity check and keeps the listener available for the JobList, PushScan and ScanEnd handshake. Do not open a second connection in the callback or start another scan from a progress event.

```swift
func waitForWiFiStart(
    button: WiFiScanButton,
    settings: ScanSettings,
    lastTransaction: UInt16?,
    saveHint: @escaping @Sendable (UInt16) -> Void,
    ready: @escaping @Sendable () -> Void,
    persist: @escaping @Sendable (ScannedPage) async throws -> Void
) async throws -> ScanSummary {
    try await button.withStart(
        discovery: .unicastOnly,
        lastTransaction: lastTransaction,
        onTransaction: saveHint,
        onReady: ready
    ) { transport in
        try await acquire(transport, settings: settings, persist: persist)
    }
}
```

Start with a nil hint. Store `onTransaction` privately per scanner for the next wait. Unicast estimates the transaction number. If the scanner signals an error while the listener remains ready, let the lights settle and try another press without restarting the listener. A failed listener needs a fresh arm.

[Working Wi-Fi device check with confirmation and restoration](https://github.com/ryanhunt/phastphotoswift/tree/0.5.11/Examples/WiFiStartCheck) · [Document acquisition example](https://github.com/ryanhunt/phastphotoswift/blob/0.5.11/Examples/WiFiDocuments/Sources/WiFiDocuments/Documents.swift)

## 5. USB Start on M-series iPads

### Embed and enable driver build 24

- Use the [0.5.11 DriverKit sources and integration instructions](https://github.com/ryanhunt/phastphotoswift/tree/0.5.11/Drivers/PhastPhotoUSBDriver) with the matching shared C header. SwiftPM alone does not embed a driver. **Build 23 can crash on a press.** Rebuild and embed build 24, keep its plain `CFBundleVersion` and reconnect USB after updating. An already attached scanner can keep the old driver active.
- Add a DriverKit extension target with the supplied C++, IIG, Info.plist and entitlement files. Link USBDriverKit, include `Sources/CPhastPhotoDriverKit/include`, and use the example’s DriverKit deployment target 22.0. Embed and sign the extension in the host’s `SystemExtensions` directory. Give it a unique bundle ID under the host ID. Use the actual extension ID when enumerating, especially if other scanner drivers are embedded.
- Sign both targets with the same paid team. The host needs `com.apple.developer.driverkit.communicates-with-drivers`. The extension needs `com.apple.developer.driverkit` and `com.apple.developer.driverkit.transport.usb` for Epson vendor `0x04B8` (1208). Start adds no further entitlement. TestFlight and App Store distribution require Apple’s USB Transport grant for this vendor. Development signing does not establish distribution approval.
- Include a Settings bundle. Direct users to **Settings → General → Drivers** to enable the driver, then reconnect the scanner. An empty list can mean a disabled driver or an unplugged scanner. Do not offer USB on iPhone or non-M-series iPad.

### Select a live attachment and wait

List services with `let devices = try USBTransport.attachedScanners(driverBundleID: driverBundleID)`. Let the user choose one live attachment. Enumeration sends no scanner commands. An attachment ID is temporary. Discard it after unplug, sleep, reset or driver restart. Refresh and require a fresh selection. Never fall back to a different device.

For a separate identity check, `try await attachment.readInfo()` briefly claims and releases that scanner. Match USB and Wi-Fi only using unique, nonempty INFO serials. Do not use product IDs, names or registry IDs to join records. **On the Start path, arm before bulk commands.** Move INFO, capability and feeder checks into the supplied session after Start.

```swift
func waitForUSBStart(
    attachment: USBTransport.Attachment,
    settings: ScanSettings,
    ready: @escaping @Sendable () -> Void,
    event: @escaping @Sendable (ScanButtonEvent) -> Void,
    persist: @escaping @Sendable (ScannedPage) async throws -> Void
) async throws -> ScanSummary {
    try await attachment.withStart(onReady: ready, onEvent: event) { usb in
        try await acquire(usb, settings: settings, persist: persist)
    }
}
```

Use this example for an FF-680W with `.usbInterrupt`. The driver queues an asynchronous eight-byte interrupt read on endpoint `0x83`. The verified Start packet is `01 01 00 00 00 00 00 00`. The first press after scanner sleep may only wake it.

`onEvent` reports `.start`, `.stop` or `.unknown(Data)` while waiting. The helper stops reading at the first Start, invokes the batch once and releases USB on return, error or cancellation. For continuous reports alongside a scan, use a single `scanButtonEvents()` consumer on an open USB transport instead. Keep app Stop and Cancel controls usable regardless of physical Stop reporting.

[USB hardware check](https://github.com/ryanhunt/phastphotoswift/blob/0.5.11/Examples/PhastPhotoHarness/PhastPhotoHarness/USBStartCheck.swift) · [Host and extension build settings](https://github.com/ryanhunt/phastphotoswift/blob/0.5.11/Examples/PhastPhotoHarness/project.yml)

## 6. Shared acquisition, settings and health

For a manual scan, use `NetworkTransport(endpoint: scanner.endpoint)`, `NetworkTransport(host: host)` or `USBTransport(attachment: selected)`. For physical Start, use only the transport passed into the callback. Do not hold a setup session open while waiting. Use the imports for your target in sections 3–6. Keep the USB function in the USB-enabled target.

```swift
import PhastPhotoProtocol
// Wi-Fi-only target
import PhastPhotoWiFi
// In the USB-enabled target, replace the line above with import PhastPhotoScanner.
```

Start with `ScanSettings.document` (also `.documentDefaults`). This preset uses 300 dpi, 24-bit colour, duplex, hardware cropping, deskew and level 1 double-feed detection. Set `settings.duplex = false` for simplex. Capture an immutable settings snapshot when arming. Use `session.info()`, `session.scannerCapabilities()` and `session.status()` for feeder, duplex, resolution, colour, dimensions, crop, deskew and double-feed options. Validate the selection and explain unsupported choices.

```swift
func acquire(
    _ transport: any ScannerTransport,
    settings: ScanSettings,
    persist: @escaping @Sendable (ScannedPage) async throws -> Void
) async throws -> ScanSummary {
    try Task.checkCancellation()
    return try await ScannerSession.withSession(
        transport: transport, requiredModel: "FF-680W"
    ) { session in
        let capabilities = try await session.scannerCapabilities()
        try capabilities.validate(settings)
        // Register this session with the coordinator for Stop and Cancel.
        // Clear it on every exit. scan checks feeder status before feeding.
        return try await session.scan(settings, onPage: persist)
    }
}
```

This example restricts acquisition to the verified FF-680W. For other manual models keep the package’s default `.listed` validation, check capabilities and display the untested status. Use `ScanSummary.pageCount` for sides and `stoppedEarly` for a graceful stop. The alternative `session.pages(settings)` stream is also available.

The `persist` callback runs in the scan loop. Hand pages promptly to a bounded writer, preserve order, propagate write failures and await pending writes before marking the import complete. Keep decoding, OCR, PDF export and uploads off that path.

Optional health reads use `try await scanner.readHealth()` or `try await ScannerHealthReader(host: host).read()`. A health failure must not block manual scanning. Wi-Fi Start separately requires the registration and UDP-table queries.

## 7. Duplex page handling

**Load FF-680W documents face down, top edge first.**

| Scanner output | Document meaning |
|---|---|
| `.a` | Front of the sheet |
| `.b` | Back of the sheet |
| `page.index` | Zero-based physical sheet number |
| `page.jpeg` | JPEG data with corrected image height |
| `page.width`, `page.height` | Actual page dimensions |
| `page.hardwareCropped` | Whether hardware cropping was applied |

Both sides of a physical sheet share the same `page.index`. Maintain this logical document order.

```text
Sheet 1 front
Sheet 1 back
Sheet 2 front
Sheet 2 back
Sheet 3 front
Sheet 3 back
```

For single-sided scanning, retain side A.

Do not apply the package's photographic front/back conventions. Do not automatically discard blank backs unless the app has an explicit blank-page removal preference.

Track physical sheet count separately from acquired page count.

Preserve all successfully acquired pages if a later sheet fails or the user stops scanning. Handle incomplete duplex pairs explicitly.

## 8. Document pipeline and performance

Feed the acquired JPEGs into the app's existing document import and processing pipeline.

- Write each acquired JPEG promptly to a unique temporary scan directory.
- Avoid retaining an entire batch of decoded images in memory.
- Preserve original JPEG data wherever possible.
- Keep expensive OCR, image processing, PDF generation and uploads off the scanner acquisition path.
- Avoid redundant cropping when `page.hardwareCropped` is true.
- Preserve page ordering, resolution and orientation.
- Reuse existing document review, rotation, deletion, reordering, OCR and save functionality.
- Clean up temporary files after successful import or explicit discard.

The scanner requires continuous polling while feeding paper. Blocking acquisition for expensive processing can cause scanner errors or jams.

## 9. Cancellation and lifecycle

**While waiting**, keep one cancellable task per selected workflow. Show **Waiting for Start** only after `onReady`. Check for paper separately when acquisition begins. Dispatch UI updates from sendable callbacks onto the main actor and ignore late events from a previous selection. A readiness failure or listener error must clear the waiting state.

For manual takeover, a changed target or leaving the foreground, cancel the waiting task and await its completion before opening another session. Disable competing actions during release. A successful wait consumes one batch. Re-arm explicitly. Do not run a background helper.

**While scanning**, keep the active session accessible to the coordinator and provide two stop operations.

**Stop after current sheet** should be the normal user-facing operation.

```swift
await session.stopAfterCurrentPrint()
```

This completes the current physical sheet, including its duplex back, before stopping. The method uses photographic terminology but applies equally to documents.

**Cancel immediately** is the emergency operation.

```swift
await session.cancelScan()
```

Cancelling the acquisition task also requests a hard cancellation. A hard cancellation may leave paper in the feeder. Prefer graceful stopping whenever possible.

- Never abandon an active scanner session.
- Allow `withSession` to finish its cleanup before starting another scan.
- Prevent concurrent scans and competing session commands.
- Keep the app foregrounded and prevent automatic screen sleep during active acquisition.
- Restore the previous idle timer behaviour after every completion or failure.
- Handle app backgrounding and interruptions safely. Do not assume iOS will allow indefinite background scanning.
- Preserve already acquired pages for review or recovery.

## 10. Error handling and user experience

Handle these conditions with useful user-facing messages and recovery actions.

- Local Network permission denied, blocked Start traffic or a receiver conflict.
- Driver unavailable, USB access denied, stale attachment or unplug during a wait.
- Scanner asleep or a Start press missed while the listener remains active.
- No scanner found.
- Remembered scanner offline.
- Scanner in use by another client.
- Unsupported or untested scanner.
- Missing document feeder.
- Empty feeder.
- Paper jam or double feed.
- Unsupported scan settings.
- Scanner connection loss or timeout.
- User cancellation.
- Insufficient storage or page persistence failure.

Use the package's typed errors and scanner status information. Avoid exposing raw protocol tokens in the normal UI.

Provide clear acquisition progress and appropriate states such as discovering, connecting, checking capabilities, scanning, stopping, processing, completed and failed.

## 11. Architecture and acceptance

Use the existing app architecture. Put scanner operations behind injectable services. Let one coordinator own the selected device, listener task, active session and pending page writes. Keep UI state on the main actor. Use fakes and synthetic pages for automation.

| Check | Expected result |
|---|---|
| Build and signing | Resolve 0.5.11. Build Release for iOS 18 simulator and device as applicable. Inspect the Wi-Fi-only build graph and binary for unexpected USB/IOKit linkage. Check the signed iPad host and embedded driver separately. |
| Selection | With two simulated scanners, only the chosen one starts. Test offline selection, ambiguous matches, DHCP reassignment, a changed serial and stale USB IDs. No automatic fallback. |
| Receiver safety | Test a match, another name, empty, failed GET, stale confirmation, lost SET reply and another receiver taking over before restore. No writes on star, reconnect, cancellation or cleanup. Preserve the prior value across relaunch. |
| iPhone Wi-Fi | With USB unplugged, test Local Network denial and recovery. With permission and explicit registration, arm, press once for two duplex sheets, verify A/B/A/B, cancel a fresh wait, re-read, re-arm and scan again. Explicitly restore and verify the original receiver if changed. |
| M-series iPad USB | Enable build 24, attach the scanner, arm before bulk I/O, cancel while waiting, then scan manually. Test one press for a two-sheet batch, unplug during a wait, reject the old attachment and reselect after reconnect. |
| Lifecycle | Repeated events cannot duplicate a batch. Test backgrounding, changing the target, manual takeover, empty feeder, graceful stop, hard cancel and recovery. No hidden listener or retained lock. |
| Import | Verify simplex, duplex, blank backs, incomplete pairs, storage failures, temporary-file cleanup, review, OCR and PDF export. Preserve successfully captured pages after partial failure. |

Use spare sheets for hardware tests. Record device, OS, scanner model, transport, driver build where applicable, and observed results. Separate automated checks from physical runs and name outstanding tests or distribution blockers. Include the [MIT licence and upstream attribution](https://github.com/ryanhunt/phastphotoswift/blob/0.5.11/LICENSE) in third-party acknowledgements.

Deliver the working integration in the app, including the UI and document pipeline. Preserve unrelated work.

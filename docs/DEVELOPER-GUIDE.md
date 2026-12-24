# Developer guide

Use this guide to add phastphotoswift to an app or [try it from a Mac](#command-line-tool).
For a first scan, follow [Installation](#installation) and [Usage](#usage).
Then choose a [scan profile](#ff-680w-scan-profiles), listen for Start over
[USB](#the-scan-button-over-usb) or [Wi-Fi](#the-scan-button-over-wi-fi), or
[read scanner health](#scanner-health). The [roadmap](ROADMAP.md) lists the hardware checks.

## Installation

Use Swift 6 and macOS 13, iOS 16 or iPadOS 16 or later. The package has no third-party dependencies.
In Xcode, add `https://github.com/ryanhunt/phastphotoswift.git` as a package dependency.
Select **Up to Next Minor Version** from **0.5.13**. Before 1.0, a new minor version can change the API.

For a Swift package, add the following entries to the dependencies and targets in `Package.swift`.
Replace `MyApp` with the name of your target.

```swift
dependencies: [
    .package(url: "https://github.com/ryanhunt/phastphotoswift.git", .upToNextMinor(from: "0.5.13")),
],
targets: [
    .target(name: "MyApp", dependencies: [
        .product(name: "PhastPhotoScanner", package: "phastphotoswift"),
        .product(name: "PhastPhotoProtocol", package: "phastphotoswift")
    ])
]
```

### Wi-Fi-only document scanning

From version 0.5.8, select only **PhastPhotoWiFi** in Xcode and `import PhastPhotoWiFi`.
For SwiftPM, replace the two product dependencies above with the following entry.

```swift
.product(name: "PhastPhotoWiFi", package: "phastphotoswift")
```

The [iOS 18 consumer](../Examples/WiFiDocuments/Package.swift) shows the SwiftPM dependency.
Add `PhastPhotoProtocol` if you want to name types such as `ScanSettings` explicitly.
For USB and automatic USB selection, keep using `PhastPhotoScanner`.

The [consumer source](../Examples/WiFiDocuments/Sources/WiFiDocuments/Documents.swift) scans
the first listed Bonjour scanner or a host you specify. It checks the document preset against
the scanner's capabilities and saves both sides as JPEGs. For multiple scanners, show the results
of `ScannerDiscovery.scanners()` and pass the chosen endpoint to `NetworkTransport(endpoint:)`.
Use `scanner.readHealth()` or `ScannerHealthReader(host: host).read()` separately from scanning.
SNMP may be unavailable. Maintenance health remains specific to the FF-680W.

Load FF-680W documents face down, top edge first. Keep the app in the foreground. To stop
between sheets, call `await session.stopAfterCurrentPrint()` from another task. For a hard
cancel, call `await session.cancelScan()` or cancel the scanning task. Let `withSession` finish
before starting another scan.

Run `Examples/WiFiDocuments/verify.sh` on a Mac with Xcode. It builds a separate Release
framework for iOS 18 and checks the build graph, symbols and linked libraries for USB and
driver dependencies. The macOS test `WiFiDocumentTests` uses a simulated scanner over TCP.

### Permissions

- **Wi-Fi**. In the app's Info.plist, explain why the app needs the local network in
  `NSLocalNetworkUsageDescription`. List `_scanner._tcp` in `NSBonjourServices` for discovery.
- **Sandboxed Mac apps**. Enable `com.apple.security.network.client` for Wi-Fi and
  `com.apple.security.network.server` to accept Wi-Fi Start connections. For USB, enable `com.apple.security.device.usb`.
  macOS refuses IOUSBHost in the sandbox, so `USBTransport` uses IOUSBLib there; its `backend` property says which one it
  chose. On an FF-680W the IOUSBLib route has done a duplex scan and received a Start press. **Unplugging and recovery from
  an interrupted scan haven't been tried on it yet** ([results](../Examples/SandboxProbe/README.md#usbtransport-results)).
- **USB on iPad**. Use an M-series iPad and embed the [driver extension](../Drivers/PhastPhotoUSBDriver/README.md).
  Add `com.apple.developer.driverkit.communicates-with-drivers` to the app. Enable the driver in
  Settings → General → Drivers. To distribute it, request the DriverKit USB Transport entitlement
  for Epson vendor ID `0x04B8` from Apple. Apple can ask for permission from Epson.
- Include the [licence text](../LICENSE) in your app. It includes the ffscan copyright notice.

### Before you scan

- Only the **FF-680W** has been tested. Discovery also lists [other untested feeders](#other-epson-scanners-untested).
- Always let a session end (`withSession` sends `FIN`). A Wi-Fi session that is never released keeps the scanner
  locked until it is switched off and on.
- Never stop polling in the middle of a page: the scanner reports a jam. Stop with `stopAfterCurrentPrint()`.
- On iOS, keep the app in the foreground while it scans.
- Photos load face up: side B is the picture, side A is the back. Side A arrives first.

## Packages

| Product | What it does |
|---|---|
| `PhastPhotoProtocol` | Wire formats only, no I/O: "IS" packets, ESC/I-2 tokens and commands, `ScanSettings` → `PARA` block, `INFO`/`STAT` parsing, the JPEG height fix, SNMP v1 messages and `ScannerHealth`. |
| `PhastPhotoWiFi` | Bonjour, subnet probing, network transport, sessions, pages, Wi-Fi Start and health. No USB driver or IOKit dependency. |
| `PhastPhotoScanner` | The client: discovery (`ScannerDiscovery` over Bonjour, `SubnetProbe` fallback), transports (`NetworkTransport` for Wi-Fi, `USBTransport` on macOS and, through a driver extension the app ships, on M-series iPads; `ScannerConnection.automatic()` to pick one), `ScannerSession` for queries and scans, `RawSpool` to write pages to disk as they arrive, `PrintAssembler` to pair each picture with its back, `ScannerWatch` to scan each stack as it is loaded, `ScannerHealthReader` for firmware and roller wear over SNMP. |
| `PhastPhotoImaging` | Image processing, no Vision: `AutoCrop` (find, straighten and crop the print), `InkFraction` (blank backs), `BackText` (keep handwriting, drop lab codes; dates), `PenInk` (a lone word written in pen is kept), `Duplicates`/`DuplicateIndex`, enhancement (`removingRedEye`, `restoredFaded`, `autoEnhanced`, `adjusted`, `RGBImage.enhancedCopy`), `PhotoMetadata` and `PhotoOrientation` (lossless), `ScanProvenance` (opt-in scanner, scan time, dpi and size in EXIF/TIFF/XMP or PDF document info), `FastFotoImport`. |
| `PhastPhotoVision` | Apple Vision: `BackReader` (OCR of print backs), `BackPolicy` (which backs to keep), `AutoRotation` (faces, then scene), `EyeFinder` (for red-eye), `VisionWarmUp`. |
| `PhastPhotoPipeline` | `PrintPipeline`: runs each print through ffscan's order (back text, crop, blank-back and fast-mode checks, duplicates, enhanced copy, rotation, metadata) and returns the files to save. Vision sits behind `PrintAnalyzer`, so tests and apps can inject results. |
| `PhastPhotoTesting` | For your test target, not your app: `SimulatedScanner` and `SimulatedTransport`, an in-memory FF-680W that keeps the reply rules learned on hardware. See [Testing your app without a scanner](#testing-your-app-without-a-scanner). |
| `phastphoto` | A small macOS command-line tool for checking the library against a real scanner. |

## Usage

Load photos face up. Run this code in an asynchronous throwing function. Supply a writable folder
as a `URL` named `folder`. The example saves both sides of each photo and releases the scanner
when the feeder is empty. For a Mac with a USB cable, replace the discovery and transport lines
with `let transport = USBTransport()`. Use `try await ScannerConnection.automatic()` to prefer USB.

```swift
import PhastPhotoProtocol
import PhastPhotoScanner

guard let scanner = try await ScannerDiscovery.firstScanner(filter: .ff680w) else { return }
let transport = NetworkTransport(endpoint: scanner.endpoint)
try await ScannerSession.withSession(transport: transport, requiredModel: "FF-680W") { session in
    print(try await session.info().productName ?? "?")       // "FF-680W"

    let status = try await session.status()
    guard status.isReady else { print(status); return }       // "feeder empty", "paper jam", ...

    // Photo preset, 600 dpi, both sides, up to 15.5 inches long
    let settings = ScanSettings.photo
    // Each page is written to disk inside the scan loop, so whole JPEGs never pile up in memory.
    for try await page in session.spooledPages(settings, to: RawSpool(directory: folder, mode: .both)) {
        print(page.name, page.width, page.height)   // side B is the picture when prints load face up
    }
}
```

Processing each print as it arrives, the way ffscan does:

```swift
import PhastPhotoImaging
import PhastPhotoPipeline
import PhastPhotoScanner

let pipeline = PrintPipeline(settings: PrintPipelineSettings(
    enhancement: EnhancementOptions(),                    // also make an enhanced copy
    metadata: PhotoMetadata(album: "Summer 1974")))
var assembler = PrintAssembler(mode: .picture)            // pairs each picture with its back
for try await page in session.pages(ScanSettings.photoDefaults.with(sideMode: .picture)) {
    for item in assembler.add(page) {
        let result = try await pipeline.process(item)     // back text, crop, rotation, metadata, ...
        for side in result.saved {                        // skipped sides: result.picture?.skipReason
            let name = "print_\(item.index + 1)\(side.side == .a ? "_back" : "").jpg"
            try side.jpeg.write(to: folder.appendingPathComponent(name))
        }
    }
}
```

Give `PrintPipeline` a `findDuplicate` closure (for example `DuplicateIndex.findDuplicate(ofJPEG:in:)` over the
pictures already saved) to flag or skip prints scanned before. Nothing is written to disk by the pipeline.

Or use the parts directly (no scanner needed):

```swift
import PhastPhotoImaging
import PhastPhotoVision

let raw = try Data(contentsOf: url)
let cropped = try AutoCrop.cropJPEG(raw)          // a scan with backing (no hardware crop): straightened, cropped
let picture = try RGBImage.decode(cropped.jpeg)
let rotation = await AutoRotation.rotation(of: picture)               // faces, then scene; .decided
let eyes = try await EyeFinder.findEyes(in: picture).map(\.position)
let enhanced = try RGBImage.enhancedCopy(of: cropped.jpeg, eyes: eyes)
let metadata = PhotoMetadata(title: "Beach", date: "1974")
let tagged = try PhotoMetadata.write(metadata, to: enhanced.data)     // lossless: no re-encode
try PhotoOrientation.setRotation(rotation.degrees, in: tagged).write(to: outputURL)
```

Scan provenance is opt-in. `ScanProvenance` writes the scanner, firmware, scan time, resolution, colour, side
and pixel size into a JPEG, PNG or TIFF as standard tags (TIFF `Make`/`Model`/`Software`/`DateTime`, EXIF
`DateTimeDigitized` with its offset, `PixelX/YDimension`, resolution, a readable `UserComment`, XMP
`aux:Firmware`), without re-encoding. TIFF files lose the time zone offset and the comment; HEIC is refused,
since ImageIO keeps almost none of the tags there. It leaves EXIF `DateTimeOriginal` alone: for a print that is
when the photo was taken (set `marksScanAsOriginal` for documents, where the scan is the original; a photo date the
file already has is never replaced). `sheetNumber` and `pageNumber` go into the summary line, and `pixelWidth` and
`pixelHeight` give it a size when there is no image to read (a PDF page). `addImage(_:to:properties:)` encodes raw
pixels with the tags. The fields, tags and PDF keys are the same as `ScanProvenance` in
[scansnipswift](https://github.com/ryanhunt/scansnipswift), so files from either read the same. `read(from:)` reads it back. PDFs have no EXIF, so the same goes into the document
information dictionary (`Subject`, `Creator`, `Producer`, `Keywords`, `CreationDate`), through PDFKit for an
existing PDF or as `CGContext` auxiliary info for one you draw. An existing PDF keeps its own `Subject` and
`Creator`, and keywords are merged; PDFKit on macOS 26 overwrites `Producer` and the dates. The serial number is
written only if you set it, never into PDFs.

**The serial number stays out of processed files.** `PrintPipeline` removes a serial the scan carries from every
picture, back and enhanced copy it returns, and reads each file back to check. If it can't be sure, it doesn't return
that file: the side is `nil`, `ProcessedPrint.withheld` lists it, and `warnings` has a message without the serial. The
scan you passed in is unchanged, so keep it and try again. Set `PrintPipelineSettings.keepSerialNumber` to leave serials
in. For copies you make yourself, `ScanProvenance.removingSerialNumber(from:)` does the same check and throws when it
fails; `hasSerialNumber(in:)` only looks. Both cover EXIF `BodySerialNumber` and XMP `aux:SerialNumber`. They don't make
a file anonymous: titles, places, maker notes and other tags stay.

```swift
let info = try await session.info()
let provenance = ScanProvenance(make: "Epson", model: info.productName, firmwareVersion: info.firmwareVersion,
                                scannedAt: Date(), resolution: 600, colorMode: "color", side: "picture",
                                software: "MyApp 1.0")
let stamped = try provenance.write(to: page.jpeg)                 // image: metadata copy, no re-encode
let pdf = try provenance.writePDF(to: pdfData, title: "Box 3")    // PDF: document info
```

Things worth knowing (details in [PROTOCOL.md](PROTOCOL.md)):

- **Hand pages off quickly.** The scanner stalls while a `scan(_:onPage:)` handler runs; do cropping and
  uploads on another task. `pages(_:)` doesn't stall the scanner but keeps every page in memory until you read it
  (~5.8 MB per 600 dpi side), so prefer `spooledPages(_:to:)`.
- **One thing at a time.** A session runs one exchange at a time: queries during a scan throw `sessionBusy`.
  `stopAfterCurrentPrint()` stops cleanly after the print that is feeding; `close()` cancels a running scan
  (`CAN `) before `FIN `. Don't await `close()` inside a scan's page handler: each would wait for the other.
- **Opening and closing can overlap.** `open()` calls made at the same time share one attempt and its result.
  Cancelling one leaves the others waiting; when all are cancelled, or `close()` is called, the scanner is released
  and they throw `CancellationError`. `isOpen` turns true only when the scanner has passed its checks and false as
  soon as a close begins. Queries throw `sessionBusy` before that and `notConnected` after it. A session can be
  opened again; an `open()` during a close waits for it to finish.
- **Stay in the foreground on iOS.** A scan that stops polling mid-page jams the scanner, and an unreleased
  session keeps it locked: keep the app active while scanning.
- **One session per stack.** `withSession` always sends `FIN` and unlocks. A Wi-Fi session that is never
  released keeps the scanner locked until it is switched off and on.
- **Sides.** Duplex scans send side A (facing down) then side B (facing up) for each print. A single-sided scan
  reads only side A, so load prints face down to get only the pictures, with about half the data.
- **Pages are cut to the paper.** With hardware crop (`ScanSettings.hardwareCrop`, on by default) the scanner
  stops at the end of each print and trims each side to it; such pages have `hardwareCropped` set, and
  `PrintPipeline` does not crop them again. Without it, firmware 18.60 returns 36 in pages with the grey backing
  (and a stack stops after one print); crop those with `AutoCrop`.
- **Models.** Discovery lists the Epson ESC/I-2 models in `ScannerModel.all` by default, and `open()` checks the
  model in `INFO` against the same list. Only the FF-680W has been tested: see below.

### Choose an iPad USB scanner

From version 0.5.9, use `USBTransport.attachedScanners(driverBundleID:)` to list scanners
for your embedded driver extension. Listing the services sends no scanner commands.
Each attachment has a temporary `id`, optional USB vendor and product IDs, and a list of possible
`models`. A shared product ID can identify several models. The list may be empty if the driver
does not expose a product ID.

```swift
let devices = try USBTransport.attachedScanners(driverBundleID: driverBundleID)
// Let the user choose an attachment from devices.
func identify(_ selected: USBTransport.Attachment) async throws -> ScannerInfo {
    try await selected.readInfo()
}
```

`readInfo()` briefly opens only that attachment and closes it on completion or error.
Compare its private `ScannerInfo.serialNumber` with the same INFO field over Wi-Fi only
when both are present, nonempty and unique. Never log the serial or infer identity from a model.
To scan, pass `USBTransport(attachment: selected)` to `ScannerSession.withSession`.

Discard the selection on unplug, reset or driver restart. If the entry changes, list again and
ask the user to choose. Never save the registry ID. The existing iPad initializer
`USBTransport(driverBundleID:)` opens only when exactly one scanner matches.

**Mixed USB hub check, 20 Dec 2026.** On an M1 iPad Pro running iPadOS 27.3, one test app
embedded the PhastPhoto and ScanSnip drivers under separate bundle IDs. With both drivers
enabled, PhastPhoto listed only the FF-680W and ScanSnip listed the iX100, iX500 and iX1500.
All four models matched their scanner replies. Swapping the driver bundle IDs returned no matches.

After cancellation before and during an Epson INFO query, a fresh query returned the same
serial number. The iX500 answered after a pre-cancelled identity lookup. Unplugging either
the FF-680W or iX500 left the other responsive. Each old selection failed both while unplugged
and after reconnection. Each scanner returned with a new attachment ID. No paper was fed.
Selection between two Epson scanners on one hub has only been tested in simulation.

### Scanner product images

`PhastPhotoScanner` bundles transparent 320 × 320 PNGs for the FF-680W and FF-640. Pass the
app's power state to select the open or closed image. Use the model from discovery
(`scanner.knownModel`), the connected session (`await session.model`), or a saved model when
the scanner is off.

```swift
import Foundation
import PhastPhotoProtocol
import PhastPhotoScanner

let openImageURL = ScannerModel.ff680w.productImageURL(isPoweredOn: true)
let closedImageURL = ScannerModel.ff680w.productImageURL(isPoweredOn: false)
if let closedImageURL {
    let png = try Data(contentsOf: closedImageURL)
    // Pass the PNG to your app's image decoder.
}
```

Other models return `nil`. A scanner that reports an empty feeder, a jam, or busy can still be
powered on. `ScannerStatus.isReady` tells you whether scanning can start.

### FastFoto-compatible capture colour

For RGB scans on the FF-680W, opt in before starting the scan.

```swift
var settings = ScanSettings.photoDefaults.with(sideMode: .picture)
settings.fastFotoColor = true
```

The CLI equivalent is `swift run phastphoto scan -photo --fastfoto-color --sides picture --out scans`.
Use a session that checks the scanner model. The option rejects greyscale, other models and
`.unchecked` sessions before sending scan parameters.

The scanner applies the [captured Windows FastFoto colour settings](PROTOCOL.md#what-epsons-software-does-on-windows-usb-capture)
to both sides, including raw JPEGs. This selects gamma 1.0, three RGB tables and an identity matrix.
Turning the option off restores the configured gamma (1.8 by default) and omits the tables and matrix.
Resolution, quality, feeder and crop settings stay as configured.

The reference was a 300 dpi USB scan. The package reproduces its colour parameters. Output has
not been compared on hardware. FastFoto may do further processing after capture. The option adds
no ICC profile. For ICC conversion, use a source profile calibrated for the selected scan settings.

### ICC colour profiles

The default is `.preserve`. Keep the original scan in `RawSpool` and set `PrintPipelineSettings.pictureColor`
for the picture and its enhanced copy. This leaves backs and scanner settings alone. Colour processing
runs after any software crop and before duplicate checking and enhancement. Crop and conversion share
one JPEG encode.

```swift
import Foundation
import PhastPhotoImaging
import PhastPhotoPipeline

let embedded = try RGBProfile.embedded(in: jpeg)  // nil if the JPEG has no ICC segments
let scanner = try RGBProfile(data: Data(contentsOf: calibrationURL))
let export = JPEGColorPolicy.convert(to: .sRGB, assumingUntagged: scanner)
let settings = PrintPipelineSettings(pictureColor: export)
let shareCopy = try export.applying(to: jpeg)      // also works outside the pipeline
```

Only supply a calibration that matches the scanner and acquisition settings, including gamma.
The FF-680W can send untagged JPEGs. Neither the gamma setting nor an inferred display colour space
identifies the scanner profile. If the source is unknown, preserve the file. Omitting the fallback
makes conversion throw `ColorProfileError.missingSourceProfile` for an untagged JPEG. An embedded
profile takes precedence. A broken ICC segment sequence throws even with a fallback.

- `.assign(scanner)` adds or replaces the profile. It leaves compressed pixels and other metadata
  intact. Use it when you know how to interpret the existing samples.
- `.convert(to: .displayP3)` or `.convert(to: .sRGB)` uses Core Graphics to recalculate the samples
  for the destination. You can also supply a custom RGB destination. Conversion can lose out-of-gamut
  colours and re-encodes the JPEG when the profiles differ.
- For decoded pixels, set `RGBImage.iccProfile` to the profile's `data` to assign it, or call
  `try image.converted(to: .sRGB)` to get new pixels. Use `RGBProfile.embedded(in:)` on the original
  JPEG to distinguish an embedded profile from a decoder's assumption.

The explicit policies accept RGB JPEGs. Leave greyscale scans on `.preserve`. These operations do
not calibrate the scanner or reproduce FastFoto's automatic corrections.

### Untested Epson printers

All 20 series below are **untested** on USB and Wi-Fi. The package recognises their names and
product IDs. A printer with no automatic document feeder scans [from the glass](#scan-from-the-glass-untested).
It must also advertise compatible JPEG and scan settings. The package uses ESC/I-2 only.
On iPad the USB driver matches interface 0, which may belong to another printer function.
An ET-2710 has answered `info`, `capa` and `status` over Wi-Fi. It has no feeder, and no glass scan
has been tried ([details](PROTOCOL.md#et-2710-queries)).

| Family | Listed series |
|---|---|
| EcoTank | ET-2700, ET-2710, ET-2800, ET-2810, ET-M2140, ET-M3140 |
| L and M | L3150, L3250, L4150, M2140, M3140 |
| WorkForce | WF-8510, WF-8590, WF-R8590 |
| PX | PX-M7050, PX-M7050FX |
| EW and XP | EW-052A, XP-2100, XP-2150, XP-2200 |

Several models share a USB product ID. For a shared `INFO` name such as `PID 1135`, `session.model`
returns the first match. Use `ScannerModel.reporting(productName:)` to see all candidates.
Report the model on the case using the [AI-assisted test guide](TEST-YOUR-SCANNER.md).

### Other Epson scanners (untested)

`ScannerModel.all` lists Epson ESC/I-2 candidates including the FF-640, WorkForce DS and ES,
RapidReceipt RR and selected multifunction printers. **Only the FF-680W has been tried.** Tell your users so:

```swift
try await ScannerSession.withSession(transport: transport) { session in
    if let notice = await session.model?.untestedNotice { show(notice) }  // nil for the FF-680W
    // ...
}
```

To accept the tested model only, as before:

```swift
let scanners = ScannerDiscovery.scanners(filter: .ff680w)
let session = ScannerSession(transport: transport, requiredModel: "FF-680W")
```

- **What differs per model.** `ScannerSession` lowers `#BSZ` to `ScannerModel.maximumBlockSize` (256 KiB on the
  small portable scanners). On the DS-1610, DS-1630 and DS-1660W side B of a duplex scan comes out upside down
  (`backSideUpsideDown`): turn it yourself. The DS-1730 gets no gamma setting (`hasFixedColor`).
- **SANE's rating.** `saneStatus` is what SANE's epsonds backend says about its own support for the model:
  `.complete` (65 models), `.good` (2), `.untested` (13), or `nil` for the FF-640, which SANE doesn't list. Use it to
  choose which model to try first. It is not a test of this package: only `isTested` is.
- **Several scans in one session.** After a scan, a model other than the FF-680W gets `FIN ` and a new `FS X` before
  the next command, because the ES-60W otherwise goes on reporting an empty feeder.
- **Cancelled on the scanner.** `scan` throws `ScannerError.cancelledOnScanner` when someone cancels on the device.
- **Feeder or glass.** `INFO` says which the scanner has (`hasDocumentFeeder`, `hasGlass`). Asking for one it lacks
  gives `noDocumentFeeder` or `noGlass`. The driver matches interface 0 on iPad.
- **Capabilities.** On an open session, inspect the feeder before choosing settings.

```swift
let limits = try await session.scannerCapabilities()
let settings = ScanSettings(resolution: 300, duplex: limits.supportsDuplex,
                            maximumLengthInches: 12, hardwareCrop: limits.feederFlags.contains("CRP"))
try limits.validate(settings)
```

`mainResolutions` and `subResolutions` each hold a list or range. `supportsResolution(_:)` checks both.
`minimumSize` and `maximumSize` use inches. Inspect `imageFormats`, `colorModes`, `gammas`, `jpegQuality`
and `cropMargins` for the other choices. `session.capabilities()` still returns raw control-mode `CAPA`.

For untested models, `scan` reads fresh capabilities before each batch. It rejects unsupported requests
before `PARA`, including duplex, crop, deskew and double-feed options. Choose a width and length within
the advertised area. Missing geometry, JPEG, colour or either resolution axis prevents scanning.
The CLI accepts custom settings outside the FF-680W presets. The named presets and standalone
`ScanSettings.validate()` retain the FF-680W limits. The tested FF-680W and explicit `.unchecked`
sessions keep their existing command sequence and validation. (A glass scan always checks the capabilities.)

- **Tests.** `SimulatedScanner` answers as an FF-680W, and `SimulatedScanner(.et2710)` as a flatbed printer. Set
  `infoBody` to another model's `#PRD` to test how your app handles it.

### Scan from the glass (untested)

**No glass scan has been tried on hardware.** The commands follow SANE, and the tests use a simulator.
The FF-680W has no glass.

```swift
try await ScannerSession.withSession(transport: transport) { session in
    let limits = try await session.scannerCapabilities()
    guard limits.info.hasGlass, let glass = limits.glassSize else { return }
    var settings = ScanSettings.glass              // 300 dpi, colour, 8.5 x 11.7 in
    settings.widthInches = min(settings.widthInches, glass.widthInches)
    settings.maximumLengthInches = min(settings.maximumLengthInches, glass.lengthInches)
    try await session.scan(settings) { page in ... }  // one page, side A
}
```

- **One page for each `scan`.** Ask the person to change the page, then call `scan` again in the same session.
- **Size.** The width and length are the area scanned, from the glass's origin. There is no offset setting.
- **Resolution.** `supportsGlassResolution(_:)` says which the glass takes. The ET-2710 lists 75 to 1200 dpi.
- **Feeder settings** (duplex, hardware crop and deskew, a crop margin, double-feed detection) are rejected with
  `ValidationError.feederOnly`. `ScannerWatch` rejects the glass: nothing says when a new page is on it.
- **An empty feeder** doesn't stop a glass scan on a scanner that has both. Use `status.isReady(for: .glass)`.
- **Crop.** The page comes with everything around it. Software crop was measured on the FF-680W's backing, so check
  its result against a white lid.

On the command line use `swift run phastphoto --host 192.0.2.10 scan --glass --out scans`.

### Foreground Start on iOS 18 and iPadOS 18

Keep one listening task for the chosen scanner while the app is active. Show **Waiting for Start**
only from `onReady`. This means the listener is armed. Check the feeder separately after Start.
For manual scanning, changing scanners or leaving the foreground, cancel the task and await its
completion before opening another session. During acquisition use `session.stopAfterCurrentPrint()`
or `session.cancelScan()`. Show failures and keep manual scanning available. Re-arm explicitly after
each batch. A press cannot launch or wake the app.

Use `model.startCapability(over: .wifi)` or `.usb` from PhastPhotoProtocol. These values describe
wire evidence, independent of permission, current availability and `isTested`.

| Model and transport | Capability | Evidence and outstanding checks |
|---|---|---|
| FF-680W Wi-Fi | `.registeredWiFi` | [iPhone 15 Pro Max, iOS 27.3](PROTOCOL.md#foreground-wi-fi-start-on-ios) and Mac duplex verified. Windows capture. No multicast entitlement on iPhone. |
| FF-680W USB | `.usbInterrupt` | Windows, Mac and [M1 iPad Pro](PROTOCOL.md#start-on-ipados) report. Mac and iPad duplex verified. |
| FF-640 USB | `.experimentalUSB` | [Epson documents a button](https://files.support.epson.com/docid/cpd5/cpd50895.pdf#page=55). Verify the descriptor, report and a duplex scan before relying on it. |
| FF-640 Wi-Fi | `.unavailable` | USB scanner. |
| Other 79 listed models, either transport | `.unverified` | No confirmed matching press trace. An Epson button assignment or a shared USB ID alone cannot establish the wire format. |

For Wi-Fi, use the selected scanner's nonempty INFO serial and freshly located endpoint.
The serial check takes a brief INFO lock and runs again when the supplied scan session opens.
Do not substitute the first scanner on a missing or ambiguous match.

```swift
let button = WiFiScanButton(endpoint: scanner.endpoint, expectedSerialNumber: serial)
let previous = try await button.startDestination()
// Only in a separate Claim action after confirming the displayed value:
// try await button.claim(replacing: previous)
try await button.withStart(discovery: .unicastOnly, onReady: { /* update UI */ }) { transport in
    try await ScannerSession.withSession(transport: transport, requiredModel: "FF-680W") { session in
        try await session.scan(.documentDefaults) { page in /* save both sides */ }
    }
}
```

The iOS default reuses the direct SNMP watcher and creates no multicast group. It needs ordinary
Local Network access, the scanner's public UDP table and incoming TCP 2968. The transaction ID is
estimated, so another press can be necessary. See [the handshake](#the-scan-button-over-wi-fi).
Only opt into `.multicastAndUnicast` on iOS when signed with
[`com.apple.developer.networking.multicast`](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy).
The [document example](../Examples/WiFiDocuments/Sources/WiFiDocuments/Documents.swift) uses only PhastPhotoWiFi.
Use the [Wi-Fi Start check](../Examples/WiFiStartCheck/README.md) for an on-device test with explicit claim and restore.

A temporary listener can reuse **this app's existing registration**. There is no confirmed way to
receive presses with an empty slot or a different registered name. Never borrow another receiver's
name. Starring, reconnecting, listening and cancellation must leave the slot alone. Store the exact
prior value privately per scanner after explicit consent. A separate user action can call
`try await button.restore(previous: previous)`. Passing nil requests an empty slot, which remains
unverified on firmware. Claim and restore compare the current value, check the device, compare again,
write once and verify. SNMP v1 cannot make this atomic. Avoid concurrent edits. If the result is
uncertain, read again before deciding what to do. Never restore automatically during cleanup.

For M-series iPads, embed [driver build 24](../Drivers/PhastPhotoUSBDriver/README.md) with the
existing entitlements. Reconnect the USB cable after updating the driver. Build 23 can crash on a press.
Choose one fresh `USBTransport.Attachment` and inspect its `startCapability`.
A changed registry ID requires fresh selection. Arming sends no bulk command.

```swift
try await attachment.withStart(onReady: { /* armed */ }, onEvent: { event in
    // .start, .stop or .unknown while waiting
}) { usb in
    try await ScannerSession.withSession(transport: usb) { session in
        try await session.scan(.documentDefaults) { page in /* save both sides */ }
    }
}
```

The helper stops reading at the first Start and releases on return, error or cancellation.
For continuous reports beside a scan, use one `scanButtonEvents()` consumer on the open transport
instead. Stop reports remain provisional. Do not depend on the physical Stop button for cancellation.
The FF-680W's first press after sleep may only wake it.

Before marking a model verified, test two attached or visible scanners, a press on the unselected
unit, sleep, repeated presses, two duplex sheets, cancellation, manual takeover, unplug and reconnect.
For Wi-Fi unplug USB, confirm the prior receiver survives listening and verify that a changed receiver
blocks restoration. Record only model, firmware, OS, transport and redacted results.

### The Scan button over USB

`USBTransport.scanButtonEvents()` listens on USB interrupt endpoint `0x83` and decodes packets. To wait for one Start
press before opening a scan session, call `USBTransport.waitForStart()` on the open transport. The Mac listener
requests one packet at the size advertised by the endpoint. On the FF-680W, an eight-byte read worked
for both a single sheet and a two-sheet duplex stack. Reuse the same transport for the scan.

```swift
let usb = USBTransport()
try await usb.open()
do {
    try await usb.waitForStart()
    try await ScannerSession.withSession(transport: usb, requiredModel: "FF-680W") { session in
        try await session.scan(.documentDefaults) { page in
            // Save each page here.
        }
    }
} catch {
    await usb.close()
    throw error
}
```

- On iPadOS use the selected attachment and updated driver described above.
- A [Windows USB capture](https://github.com/ryanhunt/phastphotoswift/blob/e1c579dfbde35effd6f643bf9a1ba8d3474d73be/docs/PROTOCOL.md#what-epsons-software-does-on-windows-usb-capture)
  confirmed the eight-byte Start packet `01 01 00 00 00 00 00 00` with no setup command. The first press after
  sleep only woke the scanner. The capture saw no Stop packet while idle.
- To check button reports without scanning, run `swift run phastphoto --usb button` while the scanner
  is awake. The command prints each raw packet and how the package decodes it.
- The USB interface stays claimed while you listen, so Epson's own software cannot use the scanner on USB.
- `ScannerWatch` starts when the feeder is ready. For a button-triggered scan, load the feeder, then run the command
  below. It waits for one Start press, scans one stack with the chosen settings, and exits.

```bash
swift run phastphoto --usb scan --on-start --preset documents --out documents
```

### Discover and claim Wi-Fi Start

Use `ScannerDiscovery.scanners(filter: .ff680w)` to populate a picker. Each update contains the full
list, including busy scanners and scanners paired to other receivers. Show `scanner.name` and
`scanner.model`. The Bonjour `isAvailable` flag is a hint. For a fresh check, `try await scanner.readAvailability()`
reads the TCP greeting and reports `.available`, `.busy(holder:)` or `.unknown`. A busy scanner can still
be registered to this app. Keep the holder's network address private.

`open()` throws `ScannerError.busy(holder:)` only if the scanner's greeting says it is in use, it refuses the lock, or it
hangs up instead of answering. A scanner that never answers the lock throws `timedOut`, and an answer that makes no sense
`unexpectedPacket` or `connectionFailed`. The holder's address is in the associated value only, not in the message.

After the user selects a `DiscoveredScanner`, read its registration and health independently.
Neither read takes a scan lock. Keep the scanner visible if either read fails.

```swift
let previous = try await scanner.startDestination() // nil for an empty destination
let mine = previous == WiFiScanButton.localReceiverName
let health = try await scanner.readHealth()
let firmware = health.firmware?.package
let sheets = health.counts?.feederSheets
```

**Claim changes the scanner's one saved Wi-Fi Start destination.** If another receiver is registered,
show the user the existing name and ask before replacing it. Only call the following from the user's
Claim action, using the exact name that was confirmed.

```swift
let button = try await scanner.claim(replacing: previous)
let selection = scanner.remembered
// Save selection locally. When the app next opens, look it up again.
let sameScanner = try await ScannerDiscovery.locate(remembered: selection)
```

`scanner.claim()` will register an empty destination or accept an existing match. It refuses to
replace a different name. The returned `button` can immediately run `withStart` as shown below.
On a later launch, create `WiFiScanButton(endpoint: sameScanner.endpoint)` after unwrapping the result.
The default receiver name is generated once and saved in the app's local user defaults. Apps managing
their own identities can pass a stable, unique name to `claim(as:replacing:)` and reuse it in
`WiFiScanButton(endpoint:receiverName:)`. Use 1–15 printable ASCII characters without parentheses.
Names are case-sensitive. Two machines using the same name can compete for presses.

`RememberedScanner` is Codable. It matches the model and Bonjour UUID across renames or address
changes. If no UUID was advertised when selected, it falls back to model and service name.
A missing selection returns nil. Keep the selection, destination and device identifiers private.

```bash
swift run phastphoto discover --details
swift run phastphoto --scanner "EPSON FF-680W" registration
swift run phastphoto --scanner "EPSON FF-680W" health
swift run phastphoto --scanner "EPSON FF-680W" claim
swift run phastphoto --scanner "EPSON FF-680W" scan -photo --on-start
```

Use the exact service name from discovery. The CLI requires an explicit `--scanner NAME` or
`--host HOST` for a claim. Add `--replace` only to transfer Start from another receiver.
`registration --show-identifiers` shows the stored and local names. For a previous installation
on this Mac, `claim --receiver NAME` with the matching name saves it locally without rewriting the
scanner. Use the same selection method for later commands, since a host and a Bonjour UUID have
separate local preferences. Discovery and normal app-initiated scans require no registration.

### The Scan button over Wi-Fi

Use `--on-start` without `--usb` to scan one stack with the selected settings after a Start press. Unplug the
scanner's USB cable because the FF-680W gives USB priority. Stop Epson Event Manager and any other
receiver using the paired name, including a Windows test receiver. Keep the Mac and scanner on the same
local network.

```bash
swift run phastphoto scan --on-start --preset documents --out documents
```

The scanner must already be [registered to this receiver](#discover-and-claim-wi-fi-start).
PhastPhoto checks the saved name before listening and again at JobList. An empty name, a mismatch
or a failed read ends the command. The receiving app must be running and listening. This path
uses IPv4, SNMP on UDP 161, discovery replies to UDP 2968, incoming TCP 2968 and the scanner's TCP port 1865.
The Mac listens for multicast and also checks the scanner's UDP listener with read-only SNMP. If the
multicast doesn't arrive, it can answer the scanner directly. No second computer is needed.

One accepted Start runs a single acquisition session until the feeder is empty. The documents preset writes
both sides of every sheet, including blank backs. For a first check use one expendable sheet. Then try
two expendable sheets and verify four distinct JPEGs. Keep original photos out of the feeder during tests.

To check multicast independently, run this command and press Start after the listening message.

```bash
swift run phastphoto button --seconds 60
```

The command resolves the IPv4 route, joins `239.255.255.253` on that interface and reports datagrams,
rejections and valid scanner announcements. It sends no discovery reply, changes no pairing and takes no
scan lock. With no active receiver the scanner may signal an error. For an active trace set
`PHASTPHOTO_WIFI_START_TRACE=1` before `swift run phastphoto scan --on-start`. Compare the UDP counts
with a capture on the same interface. Local test datagrams alone do not establish scanner delivery.
See the [Windows handoff](WIFI-START-MAC-HANDOFF.md) for the expected sequence.

The passive check can report zero even when the active command works. The fallback depends on the
FF-680W exposing its UDP table to the `public` SNMP community. The table shows when to reply but omits
the transaction number. The CLI saves one 16-bit hint in user defaults after the scanner accepts JOBW.
With no hint it tries IDs 1–32 on the first press. If the scanner signals an error and the command is
still waiting, leave it running, wait for steady lights and press Start again. Each fully exhausted
window advances by 32 for the next press. A large gap can take several presses. A received multicast
announcement supplies the exact ID immediately.

An app can supply the usual scan loop. Keep the listener alive until the session closes so it can answer
`ScanEnd`. A missing final callback adds a bounded wait after the last page. For repeated use, save the
hint from `onTransaction` per scanner and pass it as `lastTransaction` on the next call.

```swift
let button = WiFiScanButton(endpoint: scanner.endpoint)
let spool = RawSpool(directory: folder, prefix: "document", mode: .both, frontSide: .a)
try await button.withStart { transport in
    try await ScannerSession.withSession(transport: transport, requiredModel: "FF-680W") { session in
        for try await page in session.spooledPages(.documentDefaults, to: spool) {
            print(page.name)
        }
    }
}
```

### Scanner health

The package returns `ScannerHealth` over either connection. Automatic selection prefers USB.
For a specific scanner, use the selected Bonjour result or the chosen route.

```swift
let usb = try await ScannerConnection.readHealth(for: .usb)
let wifi = try await scanner.readHealth()  // selected DiscoveredScanner, lock-free SNMP
let report = try await scanner.readHealth(viaMaintenance: true)
let counts = report.counts
let roller = report.rollerKit
let firmware = report.firmware?.device
```

| Report | USB or Wi-Fi maintenance | Wi-Fi SNMP |
|---|---|---|
| Lifetime sheets, simplex, duplex, jams and double feeds | Yes | Yes |
| Roller usage, rated life, remaining fraction, replacement due | Yes | Yes |
| Roller warning threshold in sheets | `rollerKit?.warningAt` | Unavailable |
| Serial number, sleep and power-off timers | Yes | Yes |
| Firmware | `firmware?.device` | `firmware?.main`, `.network`, `.package` |
| Network addresses, network uptime, decoded clock | Unavailable | Yes |
| Parsed control INFO and maintenance INFO, CAPA and RESA | `maintenance` | Unavailable |

USB health reads always use the FF-680W's maintenance queries. On Wi-Fi, opt in with
`viaMaintenance: true` to use the same queries. This opens a brief exclusive session, so use it
between scans. It works without a Wi-Fi Start registration. If the app already has an open
`ScannerSession`, use `try await session.maintenanceReport()` on either transport. It throws
`sessionBusy` during a scan, serialises the mode changes and restores control mode before
returning. If recovery fails the session closes. Only the FF-680W has been checked.

Use `counts?.feederSheets` for lifetime throughput. A duplex sheet counts once. A roller kit
can have a different count after replacement. Missing fields are nil. The raw maintenance fields
can contain device identifiers and must be kept private. See [USB and Wi-Fi maintenance reads](PROTOCOL.md#usb-and-wi-fi-maintenance-reads)
for the counter mapping and limits of the double-feed count.

`ScannerHealthReader` reads the scanner's own report over SNMP (Wi-Fi only): firmware versions, the roller
assembly kit's count against its life (200,000 sheets on the FF-680W), lifetime counts (sheets, single-sided,
double-sided, paper jams, double feeds: the numbers on Epson Scan 2 Utility's Counter tab), the sleep and
power-off timers, the scanner's clock, uptime and network details. It needs no session and never takes the
scanner's lock, so an app can show it while another app holds the scanner. The health reader is
read-only. The tested scanner answered even while scanning and while asleep.

```swift
let health = try await ScannerHealthReader(scanner: scanner).read()      // or ScannerHealthReader(host:)
print(health.firmware?.package ?? "?")                                     // "18.60.SP14P2.FY17"
if let kit = health.rollerKit, let left = kit.remainingFraction {
    print("roller kit: \(kit.used ?? 0) of \(kit.life ?? 0) sheets, \(Int(left * 100))% left, due: \(kit.isDue)")
}
print(health.counts?.doubleFeeds ?? 0, health.power?.sleepMinutes ?? 0)     // 21, 10
```

Counts are of sheets: a duplex print counts once. A few values whose meaning isn't established are in
`health.unlabelled`, keyed by OID for SNMP or by ADF token for maintenance reads. The serial number, IPv4 address and MAC address are
personal: `displayFields()` redacts them unless asked. SNMP may be off, or its community changed, in the
scanner's Web Config; the reader then times out.

### Power timers and roller replacement

Choose the FF-680W explicitly. Use `ScannerConnection.Route.usb`, `.bonjour(scanner)` for a selected
discovery result, or `.wifi(host:)` for a known address. The same methods are available on an
open `ScannerSession`. Run these operations between scans. Each route call opens and closes its
own exclusive session. Reading health never changes a setting.

```swift
let route = ScannerConnection.Route.bonjour(scanner)  // or ScannerConnection.Route.usb
let settings = try await route.readHealth(viaMaintenance: true)
if settings.power?.sleepRange?.contains(15) == true {
    try await route.setSleepTimer(minutes: 15)
}
if settings.power?.powerOffChoices.contains(30) == true {
    let updated = try await route.setPowerOffTimer(minutes: 30)
    print(updated.power?.powerOffMinutes as Any)
}
```

The tested scanner offered 1–120 minutes for sleep and 0 (disabled), 30, 60, 120, 240, 480
or 720 minutes for power-off. Each setter checks the scanner's current limits and changes only
that timer. The calls are independent. If the second call fails, the first change can still apply.

**Roller replacement is a separate, irreversible action.** Only after replacing the kit, show the
selected scanner and its `rollerKit?.used` count to the user. After explicit confirmation, pass
that count to `resetRollerCounter(expectedCount:)` on the same route or session. A missing count
prevents the write. A changed count throws `ScannerMaintenanceError.rollerCountChanged`. The reset
targets only the kit usage. It has been tested with simulated USB and Wi-Fi scanners only.

All three calls return a `ScannerHealth` report. They skip writes if the requested value is
already set. After a write they check the acknowledgement, read back the value and check the
other timers and counts. After a lost reply, cancellation or verification error, read the report
again before deciding what to do. The package never retries a maintenance write automatically.
See [hardware checks and wire format](PROTOCOL.md#power-timers-and-roller-counter).

## Testing your app without a scanner

Add `PhastPhotoTesting` to your **test** target. `SimulatedScanner` answers ESC/I-2 as an FF-680W does and throws
where a real scanner would hang or jam (for example a command that asks for header and body in one reply), so a
mistake shows in a test and not as a locked scanner.

```swift
import PhastPhotoScanner
import PhastPhotoTesting

let scanner = SimulatedScanner()
await scanner.load(prints: [SimulatedPrint(picture: pictureJPEG, back: backJPEG), .placeholder()])
try await ScannerSession.withSession(transport: SimulatedTransport(scanner: scanner)) { session in
    for try await page in session.pages(.photoDefaults) { /* side A (the back), then side B (the picture) */ }
}
#expect(await scanner.commands.last == "FIN ")      // what your code sent, in order
```

- `load(prints:)` puts prints in the feeder; each side is sent as the scanner sends it (`#pst` with the JPEG, `#pen`
  with the height where the paper ended, `#lft` on the last side). `SimulatedPrint(singleSided:)` sends side A only.
- `.placeholder()` prints hold data ImageIO cannot open. Give real JPEGs when the test goes on to `PrintPipeline`.
- `setFeederEmpty()` makes `status()` report an empty feeder, for `ScannerWatch` and status screens.
- `feedsForever`, `statusHeaderFields`, `acceptsBlockSize`, `maxChunk` and `imageReplies` script the scanner reply
  by reply (a print stuck feeding, a busy scanner, a jam mid-page). The package's own tests use them.
- It simulates the command level, as Wi-Fi carries it. USB framing and Bonjour discovery are not simulated.

## Command-line tool

From the package directory on a Mac, list the scanners. Add `--details` to see registration,
firmware and sheet counts on the FF-680W. This command leaves the Start destination unchanged.

```bash
swift run phastphoto discover --details
```

Check the scanner status before loading a stack. For USB, put `--usb` before the command name.

```bash
swift run phastphoto status
```

```bash
swift run phastphoto scan --preset photos --sides picture --out scans
```

```bash
swift run phastphoto scan --watch --out scans
```

### FF-680W scan profiles

Use `session.pages(.photo)` or `session.pages(.document)` in Swift. The original names
`.photoDefaults` and `.documentDefaults` select the same settings. Each preset starts with
duplex 24-bit RGB, gamma 1.8, JPEG quality 90, full feeder width and hardware crop.

The CLI accepts `-photo` (also `--photo`) for `--preset photos` and `-document` (also `--document`)
for `--preset documents`. Choose one template per scan. Other settings such as `--dpi` override
its defaults. All presets work over Wi-Fi and USB, with a direct scan, `--on-start` or `--watch`.

| CLI preset | Swift settings | DPI | Maximum length at default DPI | Deskew | Double-feed detection |
|---|---|---:|---:|---|---|
| `-photo` | `.photo` | 600 | 15.5 in | On | Level 3 |
| `-document` | `.document` | 300 | 36 in | On | Level 1 |
| `--preset long-documents` | `.longDocumentDefaults` | 300 | 215 in | Off | Off |

Load photos face up for duplex scanning. Load documents face down, top edge first.
Both document presets save every side directly as a JPEG, including blank backs. The front is
`..._document_001.jpg` and the back is `..._document_001_back.jpg`. They require both sides and
cannot be combined with the photo pipeline (`--process`). For long documents, feed one sheet at a time.

```bash
swift run phastphoto scan -photo
swift run phastphoto scan -document
swift run phastphoto scan -photo --on-start --crop-margin 5 --out photos
swift run phastphoto --usb scan -document --on-start --color gray --double-feed 1 --out documents
swift run phastphoto scan --preset long-documents --dpi 200 --length 120 --out receipts
```

- Set `--double-feed off|1|3`. These are the two detection levels and the off setting on the FF-680W.
- Set `--crop-margin` to a signed integer from −20 to +20 in scanner units. Start with zero.
  Positive values allow extra border. A negative adjustment may cut into the original. By default the
  scanner uses its own margin. `--no-hardware-crop` disables hardware crop and excludes a margin.
- Use `--deskew` or `--no-deskew` to override the default.
- Use `--color rgb|gray|red|green|blue` (also `--colour`). Red, green and blue each capture one
  8-bit channel. `--gray` is shorthand for `--color gray`. Scanner gamma accepts `--gamma 1.0`
  (linear) or `--gamma 1.8`. These settings control acquisition and do not convert output ICC profiles.
- `--dpi` changes the resolution. Photos retain a 15.5-inch maximum. Documents use 36 inches
  up to 300 dpi and 15.5 inches above 300 dpi. Long documents use the FF-680W's reported limits
  of 240 inches through 200 dpi, 215 through 300 dpi and 53 above 300 dpi. For intermediate
  resolutions, the preset uses the limit of the next higher table entry.
- `--length INCHES` overrides the maximum for the whole stack. Choose a maximum long enough for
  every original. The scanner reports no advance sheet length. At 600 dpi a 36-inch request
  left the full feeder width. See the [hardware results](PROTOCOL.md#hardware-crop-at-600-dpi).
  Long documents keep the crop flag for paper-end detection, which does not guarantee width cropping.

Without a preset, `scan` and `ScanSettings()` keep their previous defaults (300 dpi, 36 inches,
deskew and double-feed detection off). The named photo defaults have changed from 300 dpi and
level 1 to 600 dpi and level 3. Document defaults now use level 1.

```swift
var settings = ScanSettings(profile: .documents, resolution: 600)
settings.cropMargin = 0
settings.doubleFeedDetection = .level1
settings.colorMode = .gray
settings.gamma = .standard
try settings.validate()
```

The profile maximum follows `resolution` until you assign `maximumLengthInches`. For document output,
use `session.spooledPages` with `RawSpool(directory: folder, prefix: "document", mode: .both, frontSide: .a)`.

### Photo processing

Add `--process` to run each print through `PrintPipeline` while the scan goes on: the untouched scans go to
`scans/raw`, the kept pictures and backs to `scans`, enhanced copies to `scans/Enhanced`. Processing runs in its
own task, so the scanner never waits for it:

```bash
swift run phastphoto scan --sides picture --process --enhance --album "Summer 1974" --out scans
```

`process` does the same for raw scans saved earlier, for example to try different settings without scanning
again:

```bash
swift run phastphoto process --sides picture --no-rotate --out reprocessed scans/raw
```

When reprocessing raw scans with grey backing, give `process` the `--software-crop` option.

Pipeline options: `--no-crop`, `--keep-blank-backs`, `--duplicates flag|skip|off` (default `flag`), `--enhance`,
`--no-rotate`, and metadata `--album`, `--title`, `--description`, `--place`, `--date YYYY[-MM[-DD]]`,
`--people "A, B"`, `--tags "X, Y"`. Raw scans keep `RawSpool`'s names (`<stamp>_scan_007_back.jpg`), which is
how `process` pairs a back with its picture; any other JPEG is processed as a picture of its own. Each print's
result is printed (saved files, skipped sides and why, back text, rotation, duplicates); a print that fails, or a
file not saved because the serial number couldn't be removed, is reported and counted, the run carries on, and the
exit status is 1. The first Vision call at a new path can take about a
minute while models load (`VisionWarmUp`). Release builds (`swift run -c release`) process prints many times
faster than Debug.

`scan --metadata` writes `ScanProvenance` into every saved JPEG: raw scans get the scanner model and firmware,
scan time, dpi, colour and side (the pixels are the scanner's, but the files are no longer byte for byte what it
sent). Processed copies of such raws keep that, with their own size and side, whether or not `process` is given
`--metadata`; `process --metadata` also stamps raws that carry nothing. `--metadata-serial` adds the serial number
(it identifies your scanner): processed copies drop a serial their raw carries, even one that is all the metadata it
has, unless `--metadata-serial` is given to that run too. A copy the serial can't be removed from isn't saved. `--watch` opens its own sessions, so its files carry the model but not the firmware or serial.
A page that can't be stamped is saved without it, with a note; it never stops a scan.

```bash
swift run phastphoto scan --metadata --sides picture --process --out scans
```

`health` prints the scanner's health report (`--show-identifiers` to include the serial, address and MAC):

```bash
swift run phastphoto health
swift run phastphoto health --maintenance
swift run phastphoto --usb health
```

Pass `--usb` to use a scanner plugged into the Mac for `info`, `capa`, `status`, `health` and `scan`.
The `--community` option applies only to Wi-Fi SNMP reads.

```bash
swift run phastphoto --usb status
```

Pass `--host <address>` (or set `PHASTPHOTO_HOST`) to skip Bonjour. `info` hides the serial number unless you
pass `--show-serial`; `discover` marks models that are not tested, and `discover --all` lists every Bonjour scanner,
not only the ESC/I-2 models. With an untested model, `info`, `status`, `capa` and `scan` print a note saying so.

`--usb button` prints what the scanner's buttons send on USB until Ctrl-C (the hardware check for the Scan button;
it sends the scanner nothing). `--seconds N` ends it after N seconds. `--session` listens with the scanner in a
session (it sends `INFO` first and `FIN` at the end). `--status` does that and also asks for the status ten times a
second, and prints the reply when it changes:

```bash
swift run phastphoto --usb button
```

## iOS test app

[`Examples/PhastPhotoHarness`](../Examples/PhastPhotoHarness) is a minimal SwiftUI app for running roadmap 1.1's
device checks on a real iPhone or iPad, where the CLI can't go. It depends on this package by path and shows,
with no polish: discovery and the local network permission outcome (including
`DiscoveryError.localNetworkDenied`), `info` and `status`, a scan of the loaded stack (`RawSpool` →
`PrintAssembler` → `PrintPipeline` with the real `VisionAnalyzer`), and each print's result: saved files, skip
reasons, back text, rotation, duplicates, the cropped image, and the metadata read back from the file (IPTC
beside XMP). The screen stays on while it scans or processes.

1. Copy `Examples/PhastPhotoHarness/Config/Local.xcconfig.example` to `Local.xcconfig` (git-ignored) and set
   your team and a throwaway bundle ID there. The committed project leaves the team unset: don't pick one in
   Xcode's Signing pane, which edits the project.
2. Open `Examples/PhastPhotoHarness/PhastPhotoHarness.xcodeproj` and run it on the device. The scheme runs a
   **Release** build, because the imaging loops are about 200 times slower in Debug; the app shows which build it
   is.
3. Tap **Find scanners**: the first browse shows the local network prompt. Try allowing and refusing it (refusal
   should show "local network access denied"; Settings > Privacy & Security > Local Network turns it back on).
   The Harness shows the selected FastFoto's open photo when connected and closed photo when offline.
   Leave discovery running to see the photo change when a selected Wi-Fi scanner leaves Bonjour and reappears.
   For USB or a manually entered address, use **Info**, **Status**, or a scan to identify the model first.
4. **Info**, **Status** (feeder empty, loaded, cover open), then **Scan the loaded stack** at 300 and 600 dpi.
   **Stop after this print** stops cleanly; **Cancel now** is the hard cancel, to see whether it jams.
5. Each print logs its time and peak memory (`phys_footprint`, sampled every 5 ms) to the screen and to
   `timings.csv`. Raw scans, results, `timings.csv` and `harness-log.txt` are in the app's Documents folder:
   open it in Files or copy it to a Mac from the device's Files tab in Finder, and reprocess raw scans there with
   `phastphoto process` to compare Mac and device Vision results.

**Process sample** runs the same spool-and-pipeline path on a synthetic print and back at the chosen resolution
(two lines of "handwriting" for OCR, a slight tilt for the crop); **Same sample again** should be flagged as a
duplicate. Use it in the simulator, where discovery finds nothing and Vision's face and scene results are fake
(its OCR did read the sample's back on iOS 26.0), and on a device to measure processing without a scanner. After changing `project.yml` or adding a source file, run `xcodegen generate`
there.

**USB on an M-series iPad.** The **PhastPhotoHarnessUSB** scheme builds the same app with the USB driver from
[Drivers/PhastPhotoUSBDriver](../Drivers/PhastPhotoUSBDriver/README.md) embedded, and adds a Wi-Fi/USB switch at the
top. It needs a paid team (DriverKit) and `HARNESS_USB_BUNDLE_ID` in `Local.xcconfig`; an App ID that already has
the DriverKit capability (such as the USB test host's) saves registering a new one. Build it from Xcode or with
`xcodebuild -scheme PhastPhotoHarnessUSB -allowProvisioningUpdates` (either creates the DriverKit profiles), install
it, turn the driver on in Settings > General > Drivers, plug the scanner in, choose **USB** and tap **Check**. If it
says "No scanner on USB", check the cable first: an iPad case can stop it going all the way in. The plain **PhastPhotoHarness** scheme stays Wi-Fi only and builds
with any team.

## Development

```bash
swift build && swift test
```

```bash
xcodebuild -scheme PhastPhoto-Package -destination 'generic/platform=iOS Simulator' build
```

CI runs the macOS tests, the tests on an iPhone simulator, an iOS device build and the DriverKit driver build.
The tests need no scanner: `SimulatedScanner` plays back the FF-680W's replies, a loopback "IS" server
exercises the Wi-Fi transport and subnet probe, and fake pipes exercise USB framing. Imaging tests use synthetic
images built in code (ffscan's own test scans, ported). Protocol fixtures are real scanner replies from ffscan
with the serial replaced.

Tests wait for events, not for clocks: `Tests/PhastPhotoScannerTests/Waiting.swift` has `eventually` and a generous
`patience`. A fixed sleep that hopes another task got far enough fails on a loaded CI runner.

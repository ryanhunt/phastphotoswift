# Developer guide

For developers and AI coding agents who integrate phastphotoswift into an app. It holds the full API, the
command-line tool, the test app and how to test. The [README](../README.md) gives the overview;
[ROADMAP.md](ROADMAP.md) gives what was checked on hardware, and when; [PLAN.md](PLAN.md) gives what comes next;
[PROTOCOL.md](PROTOCOL.md) gives the wire format this code rests on.

Rules that save time:

- Only the **FastFoto FF-680W** is supported. Discovery lists only that model, and `open()` checks it.
- Always let a session end (`withSession` sends `FIN`). A Wi-Fi session that is never released keeps the scanner
  locked until it is switched off and on.
- Never stop polling in the middle of a page: the scanner reports a jam. Stop with `stopAfterCurrentPrint()`.
- On iOS, keep the app in the foreground while it scans.
- Photos load face up: side B is the picture, side A is the back. Side A arrives first.

## Packages

| Product | What it does |
|---|---|
| `PhastPhotoProtocol` | Wire formats only, no I/O: "IS" packets, ESC/I-2 tokens and commands, `ScanSettings` → `PARA` block, `INFO`/`STAT` parsing, the JPEG height fix, SNMP v1 messages and `ScannerHealth`. |
| `PhastPhotoScanner` | The client: discovery (`ScannerDiscovery` over Bonjour, `SubnetProbe` fallback), transports (`NetworkTransport` for Wi-Fi, `USBTransport` on macOS and, through a driver extension the app ships, on M-series iPads; `ScannerConnection.automatic()` to pick one), `ScannerSession` for queries and scans, `RawSpool` to write pages to disk as they arrive, `PrintAssembler` to pair each picture with its back, `ScannerWatch` to scan each stack as it is loaded, `ScannerHealthReader` for firmware and roller wear over SNMP. |
| `PhastPhotoImaging` | Image processing, no Vision: `AutoCrop` (find, straighten and crop the print), `InkFraction` (blank backs), `BackText` (keep handwriting, drop lab codes; dates), `PenInk` (a lone word written in pen is kept), `Duplicates`/`DuplicateIndex`, enhancement (`removingRedEye`, `restoredFaded`, `autoEnhanced`, `adjusted`, `RGBImage.enhancedCopy`), `PhotoMetadata` and `PhotoOrientation` (lossless), `ScanProvenance` (opt-in scanner, scan time, dpi and size in EXIF/TIFF/XMP or PDF document info), `FastFotoImport`. |
| `PhastPhotoVision` | Apple Vision: `BackReader` (OCR of print backs), `BackPolicy` (which backs to keep), `AutoRotation` (faces, then scene), `EyeFinder` (for red-eye), `VisionWarmUp`. |
| `PhastPhotoPipeline` | `PrintPipeline`: runs each print through ffscan's order (back text, crop, blank-back and fast-mode checks, duplicates, enhanced copy, rotation, metadata) and returns the files to save. Vision sits behind `PrintAnalyzer`, so tests and apps can inject results. |
| `PhastPhotoTesting` | For your test target, not your app: `SimulatedScanner` and `SimulatedTransport`, an in-memory FF-680W that keeps the reply rules learned on hardware. See [Testing your app without a scanner](#testing-your-app-without-a-scanner). |
| `phastphoto` | A small macOS command-line tool for checking the library against a real scanner. |

## Usage

```swift
import PhastPhotoScanner

guard let scanner = try await ScannerDiscovery.firstScanner() else { return }   // Bonjour, ~3 s
try await ScannerSession.withSession(transport: NetworkTransport(endpoint: scanner.endpoint)) { session in
    print(try await session.info().productName ?? "?")       // "FF-680W"

    let status = try await session.status()
    guard status.isReady else { print(status); return }       // "feeder empty", "paper jam", ...

    // ffscan's defaults (300 dpi, deskew, double-feed detection), both sides of each print
    let settings = ScanSettings.photoDefaults.with(sideMode: .both)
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
written only if you set it, never into PDFs, and `write(to:removingSerialNumber:)` strips one from copies you
share.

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
  (`CAN `) before `FIN `.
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

### FastFoto-compatible capture colour

For RGB scans on the FF-680W, opt in before starting the scan.

```swift
var settings = ScanSettings.photoDefaults.with(sideMode: .picture)
settings.fastFotoColor = true
```

The CLI equivalent is `swift run phastphoto scan --fastfoto-color --sides picture --out scans`.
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

### Other Epson scanners (untested)

`ScannerModel.all` lists 82 Epson scanners that SANE's epsonds driver drives with the same ESC/I-2 commands: the
FF-680W, WorkForce DS and ES document scanners, RapidReceipt RR scanners and some all-in-ones. The package accepts
them over Wi-Fi and USB, but **only the FF-680W has been tried**. Tell your users so:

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
  (`backSideUpsideDown`): turn it yourself. All-in-ones report `PID` and their USB product ID as `#PRD`
  (`PID 1135`), so `session.model` is the first of the models that share it.
- **Feeder only.** A scanner whose `INFO` lists no feeder (an all-in-one with only a flatbed) can be queried, but
  `scan` throws `noDocumentFeeder`.
- **Settings are the FF-680W's.** `ScanSettings` checks the FF-680W's resolutions and 8.5 in feeder; read another
  model's `capabilities()` to see what it takes. `PrintPipeline` is made for photo prints.
- **USB.** On a Mac the transport looks for every listed product ID, claims the first vendor-specific interface and
  reads its endpoints from the descriptors. The iPad driver matches interface 0 of the listed product IDs, so an
  all-in-one whose scanner is on another interface is not found there.
- **Tests.** `SimulatedScanner` answers as an FF-680W; set its `infoBody` to another model's `#PRD` to test how your
  app handles it.

### The Scan button over USB (not confirmed on hardware)

`USBTransport.scanButtonEvents()` gives the scanner's Start and Stop buttons as they are pressed, from USB interrupt
endpoint `0x83`. It sends the scanner nothing, and scans and queries on the same transport go on beside it.

```swift
let usb = USBTransport()
try await usb.open()
for try await event in usb.scanButtonEvents() {
    if event == .start { /* scan the loaded stack on this transport */ }
}
```

- **Mac only.** On an iPad the stream fails at once: the driver extension has no call for the interrupt endpoint yet.
- **The packet format is a public project's report** (8 bytes, first byte `01` for Start and `02` for Stop;
  [PLAN.md](PLAN.md) 13.1). Three hardware runs (11 December 2026) saw no packets, idle or in a session, and
  no change in the status reply on a press; do not rely on this until a run shows packets. Check with
  `swift run phastphoto --usb button`, which prints each raw packet. A packet that fits neither comes back as
  `.unknown(Data)`.
- A press while the scanner sleeps may only wake it.
- The USB interface stays claimed while you listen, so Epson's own software cannot use the scanner on USB.
- `ScannerWatch` does not use the button yet: it still scans when photos are loaded.
- Over Wi-Fi the button's route is not known.

### Scanner health

`ScannerHealthReader` reads the scanner's own report over SNMP (Wi-Fi only): firmware versions, the roller
assembly kit's count against its life (200,000 sheets on the FF-680W), lifetime counts (sheets, single-sided,
double-sided, paper jams, double feeds: the numbers on Epson Scan 2 Utility's Counter tab), the sleep and
power-off timers, the scanner's clock, uptime and network details. It needs no session and never takes the
scanner's lock, so an app can show it while another app holds the scanner, even during a scan, and reading it
doesn't wake a sleeping scanner. It only reads:
nothing can change a setting.

```swift
let health = try await ScannerHealthReader(scanner: scanner).read()      // or ScannerHealthReader(host:)
print(health.firmware?.package ?? "?")                                     // "18.60.SP14P2.FY17"
if let kit = health.rollerKit, let left = kit.remainingFraction {
    print("roller kit: \(kit.used ?? 0) of \(kit.life ?? 0) sheets, \(Int(left * 100))% left, due: \(kit.isDue)")
}
print(health.counts?.doubleFeeds ?? 0, health.power?.sleepMinutes ?? 0)     // 21, 10
```

Counts are of sheets: a duplex print counts once. A few values whose meaning isn't established are in
`health.unlabelled`, keyed by OID. The serial number, IPv4 address and MAC address are
personal: `displayFields()` redacts them unless asked. SNMP may be off, or its community changed, in the
scanner's Web Config; the reader then times out.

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

```bash
swift run phastphoto discover
```

```bash
swift run phastphoto status
```

```bash
swift run phastphoto scan --dpi 600 --deskew --double-feed 1 --sides picture --out scans
```

```bash
swift run phastphoto scan --watch --out scans
```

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

Scans use hardware crop by default: the scanner stops at the end of each print and cuts each side to the paper
(on firmware 18.60 it otherwise ignores the end of the paper and returns 36 in pages). `scan --no-hardware-crop`
turns it off, and `scan --length INCHES` sets the longest print (default 36). `process` assumes raws from such
scans; give it `--software-crop` for raws that still have the grey backing around the print.

Pipeline options: `--no-crop`, `--keep-blank-backs`, `--duplicates flag|skip|off` (default `flag`), `--enhance`,
`--no-rotate`, and metadata `--album`, `--title`, `--description`, `--place`, `--date YYYY[-MM[-DD]]`,
`--people "A, B"`, `--tags "X, Y"`. Raw scans keep `RawSpool`'s names (`<stamp>_scan_007_back.jpg`), which is
how `process` pairs a back with its picture; any other JPEG is processed as a picture of its own. Each print's
result is printed (saved files, skipped sides and why, back text, rotation, duplicates); a print that fails is
reported, the run carries on, and the exit status is 1. The first Vision call at a new path can take about a
minute while models load (`VisionWarmUp`). Release builds (`swift run -c release`) process prints many times
faster than Debug.

`scan --metadata` writes `ScanProvenance` into every saved JPEG: raw scans get the scanner model and firmware,
scan time, dpi, colour and side (the pixels are the scanner's, but the files are no longer byte for byte what it
sent). Processed copies of such raws keep that, with their own size and side, whether or not `process` is given
`--metadata`; `process --metadata` also stamps raws that carry nothing. `--metadata-serial` adds the serial number
(it identifies your scanner): processed copies drop a serial their raw carries unless `--metadata-serial` is given
to that run too. `--watch` opens its own sessions, so its files carry the model but not the firmware or serial.
A page that can't be stamped is saved without it, with a note; it never stops a scan.

```bash
swift run phastphoto scan --metadata --sides picture --process --out scans
```

`health` prints the scanner's health report (`--show-identifiers` to include the serial, address and MAC):

```bash
swift run phastphoto health
```

Pass `--usb` to use a scanner plugged into the Mac instead of Wi-Fi (`info`, `capa`, `status` and `scan`; `health`
is Wi-Fi only):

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

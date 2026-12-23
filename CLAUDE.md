# CLAUDE.md

Guidance for AI coding agents (and humans) working on phastphotoswift: Swift packages for the Epson FastFoto
FF-680W scanner, ported from the Python project [ffscan](https://github.com/eg7eg7/ffscan). It is a
library for iOS, iPadOS and macOS apps, with no UI. Read docs/DEVELOPER-GUIDE.md for the API (README.md is the short overview, in Simple Technical English) and docs/PROTOCOL.md before
touching scanner code; docs/ROADMAP.md lists what is ported and what is next. On Windows (no Swift build), only
docs/WINDOWS-BUTTON-CAPTURE.md applies: capturing the scanner's buttons with USBPcap and Wireshark.

## Ground rules

- **This repository is public. Never commit anything personal:** scanner serial numbers or hostnames
  (`EPSONxxxxxx.local`), real IP addresses (use `192.0.2.x`), Bonjour names of other devices, emails, names or
  text from people's photos, or home paths.
- **Never commit photos or scanner output.** `.gitignore` blocks `*.jpg` and `scans/`. Test images are
  synthetic, built in code.
- Keep upstream attribution: LICENSE carries ffscan's copyright line, docs/PROTOCOL.md says which upstream
  commit it was copied from. When porting more of ffscan, note the upstream commit in the change.

## Commands

```bash
swift build && swift test                       # macOS; no scanner needed
xcodebuild -scheme PhastPhoto-Package -destination 'generic/platform=iOS Simulator' build
swift run phastphoto discover|info|capa|status  # against a real scanner on the network
swift run phastphoto --usb button [--session | --status] [--seconds N]   # print the scanner's button packets (Mac, USB)
swift run phastphoto scan --dpi 300 --out scans [--process]
swift run phastphoto process --sides picture --out reprocessed scans/raw   # no scanner needed
xcodebuild -project Examples/PhastPhotoHarness/PhastPhotoHarness.xcodeproj -scheme PhastPhotoHarness \
  -destination 'generic/platform=iOS Simulator' build   # iOS test app; `xcodegen generate` there after adding files
swift Tools/extract-ff680w-drawing.swift [--out EpsonArtwork]   # FF-680W line drawing from the installed Epson manual
```

## Layout

| Path | Role |
|---|---|
| `Sources/PhastPhotoProtocol` | Pure wire formats, no I/O: `ScannerModel` (the ESC/I-2 models SANE's epsonds lists: names, USB IDs, `#PRD`, quirks; only the FF-680W tested), `ISPacket`, `ScannerHello`, `ESCI2` tokens/parameters/commands/reply header, `ScanSettings` (+ `photoDefaults`, length limit), `SideMode`/`ScanSide`, `ScannerInfo`/`ScannerStatus` (+ friendly text), `JPEGHeight`, `ScanButtonEvent` (USB button packets, not confirmed on hardware: one run saw none); `SNMP` (v1 Get/GetNext in BER), `ScannerHealth` + `EpsonMIB` (OIDs) |
| `Sources/PhastPhotoScanner` | `ScannerTransport` protocol; `NetworkTransport` (Network.framework), `USBTransport` (macOS: IOUSBHost, or IOUSBLib in the App Sandbox (`IOUSBLibPipes`; unplugging, recovery and reset not yet tried on hardware); iPadOS: `DriverKitPipes` through the driver extension; all behind a fakeable pipes protocol), `ScannerConnection` (pick a transport); `ScannerDiscovery` (Bonjour, FF-680W filter), `SubnetProbe`; `ScannerSession` (actor: serialised exchanges, model check, scan loop, graceful stop); `RawSpool`, `PrintAssembler`, `ScannerWatch`; `ScannerHealthReader` (SNMP over UDP, `SNMPClient`, no lock) |
| `Sources/PhastPhotoImaging` | No Vision. `RGBImage` (R,G,B bytes, stored orientation, ICC kept) and `JPEGWriting` (derived JPEGs keep metadata); crop: `PhotoBox` → `PhotoQuad` → `AutoCrop` (+ `CropSampling`); `InkFraction`; `BackText`, `PenInk` (lone words in pen, not in ffscan); `Duplicates`/`DuplicateIndex` (Pillow-compatible Lanczos in `DuplicatesResample`); `Enhance`/`EnhancedCopy` (Pillow arithmetic by hand); `PhotoMetadata`, `PhotoOrientation` (lossless); `FastFotoImport` |
| `Sources/PhastPhotoVision` | Apple Vision, depends on Imaging: `BackReader`, `BackPolicy`, `AutoRotation`, `EyeFinder`, `VisionSupport` (timeouts, `VisionWarmUp`). Pure decision functions are separate from Vision calls so they can be unit tested |
| `Sources/PhastPhotoPipeline` | `PrintPipeline` (ffscan's `process_page` order over one print, returns data, writes nothing), `PrintAnalyzer` (Vision behind a protocol; `VisionAnalyzer` is the real one), `SideMode` → `BackPolicy` mapping |
| `Sources/CPhastPhotoDriverKit` | C client for the iPadOS USB driver (IOKit has no Swift module on iOS) and `PhastPhotoUSBProtocol.h`, the selectors shared with the driver |
| `Sources/CPhastPhotoIOUSBLib` | macOS only: C calls to IOKit's IOUSBLib plug-in (COM-style, not callable from Swift), for USB in the App Sandbox. Never clears a stall on open |
| `Drivers/PhastPhotoUSBDriver` | DriverKit driver extension (C++, `.iig`) apps embed for USB on M-series iPads, and `TestHost`, an iPad app that embeds it for on-device checks; `project.yml` (XcodeGen). Signing in a git-ignored `Config/Local.xcconfig` (paid team). Worked on an iPad Pro M1 |
| `Sources/phastphoto` | Developer CLI: `main.swift` (arguments, commands), `PrintFolder.swift` (`PrintFolder` saves pipeline results, `ProcessingQueue` for `scan --process`, `RawScanFiles` pairs saved raw scans); tested by `Tests/phastphotoTests` |
| `Examples/PhastPhotoHarness` | SwiftUI iOS/iPadOS app for roadmap 1.1's device checks (discovery and permission, info/status, scan → pipeline, time and peak memory per print, synthetic sample). XcodeGen `project.yml`; the generated project is committed; team unset (`Config/Local.xcconfig`, git-ignored) |
| `Sources/PhastPhotoTesting` | The `PhastPhotoTesting` product, for apps' tests and ours: `SimulatedScanner` (in-memory ESC/I-2 scanner that enforces the reply rules; extend it when hardware teaches a new one), `SimulatedTransport`, `SimulatedPrint` with `load(prints:)`. `Tests/PhastPhotoTestingTests` uses only the public API. `ISTestServer` (loopback "IS" server) is in `Tests/PhastPhotoScannerTests/NetworkTransportTests.swift` |
| `Tools/extract-ff680w-drawing.swift` | Script, not in the package: reads the user's installed Epson User's Guide (CGPDFScanner) and writes the scanner's front drawing without callouts as PDF, SVG and PNG. Epson's artwork: the script holds none, its output goes to git-ignored `EpsonArtwork/`; never commit it |

Imaging code works on synthetic images in tests; per-pixel loops are ~200x slower in Debug, so keep test images
small and hot loops on unsafe buffers. Do not tune crop, ink or duplicate thresholds without real scans
(roadmap 1.2): they were measured upstream.

## Scanner facts that cost time to learn (from ffscan)

- Photos load face up: **side B is the picture**, side A the back of the print. A is sent first. Single-sided
  scans read only side A (face down). `PARB` always answers `#parFAIL`: no per-side settings.
- Keep polling `IMG ` while it returns empty. Stopping early aborts the page and the scanner reports a jam.
- The JPEG SOF carries the *requested* height; `JPEGHeight.replacing` patches in the `#pen` height.
- The scanner sends at most `reply_len` bytes; pull bodies with empty requests. **Never ask for header and
  body in one reply** (`replyLength` > 64 on a command): the scanner stops answering and stays locked even after
  the connection drops, until it is switched off and on. `SimulatedScanner` throws `wouldHang` for this.
- Send `#BSZ` (1 MiB): without it every 64 KB block costs two Wi-Fi round trips.
- Prefer IPv4: Bonjour names also resolve to IPv6 link-local, and an IPv6 session once left an invisible lock.
- USB: same commands as raw bulk transfers, no lock; header and parameter block must be **separate** writes.
- USB, a session killed mid-scan: the scan keeps running and the scanner takes only `IMG `, `CAN `, `FIN ` until
  it ends. `1C 58` or a device reset then wedges USB until a power cycle, and the print jams after ~30 s unpolled.
  `USBTransport.open` probes with `IMG ` first and ends such a scan (docs/PROTOCOL.md). Never read a USB reply into
  a buffer shorter than it could be: the overrun loses it and stalls the pipe.
- The feeder takes the **bottom** sheet first. At 600 dpi hardware crop cuts the length but not the width.
- Paper-end detection (`PEDT`) needs hardware crop (`CRP `) on firmware 18.60: without it every page is the full
  `#ACQ` height (36 in) and a stack stops after one print. `ScanSettings.hardwareCrop` is on by default; its pages
  (`ScannedPage.hardwareCropped`) have no backing, so the pipeline must not crop them in software. (ffscan, on
  newer firmware, found `CRP ` a no-op and never sends it.)

- **Other ESC/I-2 models are accepted but untested.** `ScannerModel.all` (81 models: 80 from SANE's epsonds backend, plus the FF-640:
  facts only, never its GPL code) drives discovery, the session's model check and USB matching. Never call them
  supported or tested in docs; set `isTested` on a model only after a hardware run.
  `saneStatus` is SANE's claim about its own backend, a hint for what to try first, never support here. Keep the iPad driver's
  `idProductArray` in step with the list (`ScannerModelTests` checks it).

- **Glass** (`ScanSettings.glass`, `#FB `): written from SANE's behaviour and tested only with `SimulatedScanner(.et2710)`.
  One page per scan; its `#pen` ends the transfer, so never poll `IMG ` after it. Don't call it working until a
  hardware run (docs/ROADMAP.md).

## Conventions

- Swift 6 language mode, strict concurrency, no warnings. No third-party dependencies.
- Tests use Swift Testing. Add a check for any new parser, threshold or image heuristic, and break the code
  once to see the test fail.
- Tests that open loopback sockets (`ISTestServer`, `UDPAgent`) take the `.loopbackSockets` trait: they run on
  macOS only, since loopback networking on GitHub's iOS simulators fails at random. Avoid wall-clock assertions:
  wait for an event with `eventually` (generous `patience`, `Tests/PhastPhotoScannerTests/Waiting.swift`), not a fixed sleep.
- Session-level logic lives in `ScannerSession`, transport-specific framing in the transport. A USB transport
  must send each chunk passed to `transfer` as its own bulk transfer.
- `ScanProvenance` has the same fields, tags and PDF keys as scansnipswift's (`Sources/ScanSnipMetadata`): change
  both, or say in the doc comment where they differ. Here `marksScanAsOriginal` is off by default and the summary
  is not written to `dc:description` (a print's description is what is written on its back).
- CI runs only when started by hand (`gh workflow run ci.yml --ref <branch>`) and isn't required for merging, so run the
  tests locally before a merge: `swift test`, plus the iOS and driver builds in `ci.yml` when a change touches them. Start
  CI on the final commit before a release: its Swift can be older than yours and reject code that compiles locally.

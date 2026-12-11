# phastphotoswift

Swift packages for the Epson **FastFoto FF-680W** photo scanner. Use them in iOS, iPadOS and macOS apps.
The packages also accept other Epson scanners that use the same commands (ESC/I-2), but these are not tested.

The packages have no user interface. Your app supplies the interface. They are a Swift port of
[eg7eg7/ffscan](https://github.com/eg7eg7/ffscan) (Python, MIT), which found the network protocol of the scanner.

## What the packages do

- Find the scanner on the local network.
- Scan prints over Wi-Fi, or over USB on a Mac or an M-series iPad. Each print is cut to its paper.
- Process the scans on the device: crop and straighten, skip blank backs, read the writing on the back of a print,
  turn the picture upright, find duplicates, make an enhanced copy, and write photo metadata.
- Read the health report of the scanner: firmware, roller wear, counts, jams and timers.
- Write scan information into the files (optional).
- Test your app without a scanner.

## Status

This is version 0.5. Until version 1.0, a minor version (for example 0.6) can change the API.

We tested the packages with one scanner only: the **FastFoto FF-680W** (firmware 18.60).

The packages also accept 81 other Epson scanners that use the same ESC/I-2 commands: WorkForce DS and ES document
scanners, RapidReceipt RR scanners, and some printers with a scanner. `ScannerModel.all` has the list. The list
comes from the epsonds driver of [SANE](https://gitlab.com/sane-project/backends). **We did not test these
scanners, over Wi-Fi or USB.** Know these limits:

- Scans with these scanners can fail.
- The processing steps are for photo prints. They can give bad results for documents and receipts.
- A printer with only a flatbed cannot scan. The packages use the document feeder only.
- Over USB on an iPad, some printers with a scanner are not found.

If you try one of these scanners, please open an issue and tell us the result.

| Path | Tested on a real scanner |
|---|---|
| Wi-Fi from a Mac | Yes: one side and two sides |
| Wi-Fi from an iPhone | Yes: 300 and 600 dpi |
| USB from a Mac | Yes: 600 dpi, a stack of 27 prints, cancel, recovery, unplugging |
| USB from an iPad (M-series) | Yes: 600 dpi, recovery, unplugging |
| Processing | A first run on four prints. Duplicates and enhancement are not yet judged on real scans |
| Scanner health (Wi-Fi) | Yes |
| Scan button (USB, Mac only) | No. The code is from a public report, and tests on a scanner showed no button presses. Do not use it yet |

The [roadmap](docs/ROADMAP.md) shows what is tested, and the [plan](docs/PLAN.md) shows what is next.

## Packages

| Product | Use it to |
|---|---|
| `PhastPhotoScanner` | Find the scanner, scan over Wi-Fi or USB, and read its health report. |
| `PhastPhotoProtocol` | Make and read the messages of the scanner. It has no network or USB code. |
| `PhastPhotoImaging` | Process scans without Vision: crop, blank backs, duplicates, enhancement, metadata. |
| `PhastPhotoVision` | Read the backs of prints and turn pictures upright with Apple Vision. |
| `PhastPhotoPipeline` | Do all the processing steps for each print, in the correct order. |
| `PhastPhotoTesting` | Test your app without a scanner. A simulated FF-680W for your test target. |
| `phastphoto` | Test the packages with a real scanner. A command-line tool for the Mac. |

## Requirements

- iOS 16, iPadOS 16 or macOS 13, or a later version.
- Swift 6.
- For USB on an iPad: an iPad with an M-series chip. Your app must include the driver extension in
  [Drivers/PhastPhotoUSBDriver](Drivers/PhastPhotoUSBDriver/README.md). USB on an iPhone is not possible.
- No third-party dependencies.

## Install

Add the package to `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/ryanhunt/phastphotoswift.git", .upToNextMinor(from: "0.5.0")),
],
targets: [
    .target(name: "MyApp", dependencies: [.product(name: "PhastPhotoScanner", package: "phastphotoswift")]),
]
```

Use `.upToNextMinor`. It gets 0.5 fixes only. A plain `from:` also gets 0.6, which can change the API.

### Permissions

- **iOS and iPadOS:** add `NSLocalNetworkUsageDescription` to the Info.plist of the app (say why you need the
  scanner), and add `_scanner._tcp` to `NSBonjourServices`. The first search shows the permission prompt.
- **macOS (sandboxed):** turn on the `com.apple.security.network.client` entitlement. For USB, also turn on
  `com.apple.security.device.usb`.
- **USB on an iPad:** include the driver extension, with the
  `com.apple.developer.driverkit.communicates-with-drivers` entitlement. The user turns the driver on in
  Settings > General > Drivers.

## Quick start

```swift
import PhastPhotoScanner

guard let scanner = try await ScannerDiscovery.firstScanner() else { return }   // Bonjour, about 3 s
try await ScannerSession.withSession(transport: NetworkTransport(endpoint: scanner.endpoint)) { session in
    let status = try await session.status()
    guard status.isReady else { print(status); return }       // "feeder empty", "paper jam", ...

    // 300 dpi, both sides of each print. Each page goes to disk as it arrives.
    let settings = ScanSettings.photoDefaults.with(sideMode: .both)
    for try await page in session.spooledPages(settings, to: RawSpool(directory: folder, mode: .both)) {
        print(page.name, page.width, page.height)   // side B is the picture when prints load face up
    }
}
```

For USB, use `USBTransport()` as the transport, or let `ScannerConnection.automatic()` select one. The
[developer guide](docs/DEVELOPER-GUIDE.md#usage) shows the processing pipeline and the other parts.

Three rules prevent most problems:

1. Let each session end. `withSession` does this. A Wi-Fi session that does not end keeps the scanner locked until
   you switch the scanner off and on.
2. Do not stop in the middle of a page. Stop with `stopAfterCurrentPrint()`.
3. On iOS, keep the app in the foreground while it scans.

## Before you publish your app

1. For USB on an iPad, ask Apple for the DriverKit USB Transport entitlement for vendor ID `0x04B8` (Epson). Apple
   can ask for permission from Epson. See the [driver notes](Drivers/PhastPhotoUSBDriver/README.md).
2. Write a clear reason in `NSLocalNetworkUsageDescription`.
3. Include the text of the [LICENSE](LICENSE) file in your app. It has the copyright line of ffscan.

## Documentation

| Document | Contents |
|---|---|
| [Developer guide](docs/DEVELOPER-GUIDE.md) | The full API, the command-line tool, the test app and the tests. Written for developers and AI coding agents. |
| [Roadmap](docs/ROADMAP.md) | What is ported from ffscan and what is tested on hardware. |
| [Plan](docs/PLAN.md) | What is next. |
| [Protocol notes](docs/PROTOCOL.md) | The messages of the scanner, from ffscan and from hardware. |
| [iPad driver](Drivers/PhastPhotoUSBDriver/README.md) | How to build, sign and turn on the USB driver extension. |

## Development

```bash
swift build && swift test
```

The tests do not need a scanner. To test with a real scanner, use the `phastphoto` tool. The test app for iPhone and
iPad is in `Examples/PhastPhotoHarness`. The [developer guide](docs/DEVELOPER-GUIDE.md#development) tells you how to
use them.

## Credits and licence

The licence is MIT. Read [LICENSE](LICENSE).

The protocol work, the scanner facts in [docs/PROTOCOL.md](docs/PROTOCOL.md) and the logic of this port come from
[ffscan](https://github.com/eg7eg7/ffscan) by the ffscan contributors. ffscan also has the MIT licence.

This project is not affiliated with Epson, and Epson does not endorse it. FastFoto is a trademark of Seiko Epson
Corporation.

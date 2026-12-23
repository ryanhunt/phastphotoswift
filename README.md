# phastphotoswift

**Version 0.5.12** · [Developer guide](docs/DEVELOPER-GUIDE.md) · [MIT licence](LICENSE)

Use this Swift package to scan photos and documents with an Epson FastFoto FF-680W.
Your app controls the scanner and provides the user interface.

## What you can do

- Use the FF-680W Start button over Wi-Fi on iPhone or Mac, or over USB on an M-series iPad or Mac. [See the test results](docs/DEVELOPER-GUIDE.md#foreground-start-on-ios-18-and-ipados-18).
- Scan a stack of photos or documents. The scanner can crop and straighten each sheet.
- Read text on the back of a photo, find duplicate photos and save enhanced copies.
- Check the firmware, sheet count and roller wear. Set the sleep and power-off timers.

## What you need

Use Swift 6 with macOS 13, iOS 16 or iPadOS 16 or later.
Wi-Fi works on Mac, iPhone and iPad. USB works on Mac and on an M-series iPad
with the [USB driver](Drivers/PhastPhotoUSBDriver/README.md).

For a Wi-Fi-only app, use `PhastPhotoWiFi` from version 0.5.8 or later.
See the [iOS 18 document example](docs/DEVELOPER-GUIDE.md#wi-fi-only-document-scanning).

**Only the FF-680W has been tested.** The FF-640, other Epson feeders and all 20 listed Epson
multifunction printer series are **untested**. Scanning requires compatible ESC/I-2 settings.
The package can also scan from the glass of a flatbed. We tested this only with a simulator.

[Find your printer](docs/DEVELOPER-GUIDE.md#untested-epson-printers) or
[test your scanner with an AI agent and share feedback](docs/TEST-YOUR-SCANNER.md).
A report is useful even if you cannot scan.

We tested the roller counter reset only with a simulator.

## Get started

[Install the package](docs/DEVELOPER-GUIDE.md#installation) and
[scan your first stack](docs/DEVELOPER-GUIDE.md#usage).
You can also [try the command-line tool on a Mac](docs/DEVELOPER-GUIDE.md#command-line-tool).

See the [hardware test results](docs/ROADMAP.md#status) and [scanner protocol](docs/PROTOCOL.md).

This project is based on [ffscan](https://github.com/eg7eg7/ffscan).
It is independent of Epson. FastFoto is a trademark of Seiko Epson Corporation.

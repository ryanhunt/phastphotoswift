#!/bin/bash
# Run on a Mac with Xcode. Inspect a separate consumer, since package tests also use USB.
set -euo pipefail
cd "$(dirname "$0")"
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

xcodebuild -scheme WiFiDocuments -configuration Release -destination 'generic/platform=iOS' \
    -derivedDataPath "$out" CODE_SIGNING_ALLOWED=NO build > "$out/build.log" 2>&1 || {
    tail -100 "$out/build.log"
    exit 1
}
grep "Target '" "$out/build.log"
binary=$(find "$out/Build/Products/Release-iphoneos" -path '*/WiFiDocuments.framework/WiFiDocuments' -type f -print -quit)
test -n "$binary"
xcrun vtool -show-build "$binary" | tee "$out/version"
grep -Eq 'minos 18\.0$' "$out/version"
xcrun otool -L "$binary" | tee "$out/libraries"
xcrun nm "$binary" | xcrun swift-demangle > "$out/symbols"
for api in Documents.scan Documents.scanOnStart WiFiScanButton.withStart ScannerDiscovery.firstScanner NetworkTransport ScannerSession.pages ScannerSession.cancelScan ScannerHealthReader; do
    grep -Fq "$api" "$out/symbols" || { echo "Missing $api"; exit 1; }
done
# Check the build graph and compilation as well, so dead stripping cannot hide a USB dependency.
if grep -E 'PhastPhotoScanner|CPhastPhotoDriverKit|USBTransport|DriverKitPipes|IOUSBLib|TransportChoice\.swift|IOUSBHost|IOKit\.framework|-framework IOKit' \
    "$out/build.log" "$out/libraries" "$out/symbols"; then
    echo "Unexpected full scanner or USB dependency"
    exit 1
fi
echo "Verified iOS 18 Release network consumer"

#!/bin/bash
# Builds the probe once and signs it twice: with and without App Sandbox. Runs nothing and touches no scanner.
# SIGN_IDENTITY: a code signing identity from your keychain; ad hoc ("-") if unset.
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release --jobs "${JOBS:-4}"
binary="$(swift build -c release --show-bin-path)/SandboxProbe"
out=.build/probe
rm -rf "$out"
for variant in unsandboxed sandboxed; do
    app="$out/$variant.app"
    mkdir -p "$app/Contents/MacOS"
    cp "$binary" "$app/Contents/MacOS/SandboxProbe"
    cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key><string>SandboxProbe</string>
	<key>CFBundleIdentifier</key><string>com.example.phastphoto.sandboxprobe.$variant</string>
	<key>CFBundleName</key><string>SandboxProbe</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>1.0</string>
	<key>CFBundleVersion</key><string>1</string>
	<key>LSMinimumSystemVersion</key><string>13.0</string>
	<key>LSUIElement</key><true/>
</dict>
</plist>
PLIST
    entitlements=()
    if [ "$variant" = sandboxed ]; then entitlements=(--entitlements sandboxed.entitlements); fi
    codesign --force --options runtime --sign "${SIGN_IDENTITY:--}" ${entitlements[@]+"${entitlements[@]}"} "$app"
    codesign --verify --strict "$app"
    echo "built $app"
done

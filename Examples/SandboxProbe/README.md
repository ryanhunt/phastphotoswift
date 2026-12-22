# Sandbox probe

Does USB scanning work for a Mac app in the App Sandbox? This is one small app, signed twice: once as it is and once
with `com.apple.security.app-sandbox` and `com.apple.security.device.usb`. Run both on the same Mac and scanner and
compare.

**Result: no, not with IOUSBHost.** On macOS 27.3.1 the FF-680W works over USB from the unsandboxed app, and macOS
refuses the same program in the sandbox, even with the USB entitlement (23 Dec 2026, [results](#results)). ScanSnip saw
the same with ScanSnap scanners on macOS 27.2, where IOUSBLib did work in the sandbox. IOUSBLib isn't tried here yet.

```bash
./build.sh
```

This builds `.build/probe/unsandboxed.app` and `.build/probe/sandboxed.app` and runs nothing. They are signed ad hoc unless
`SIGN_IDENTITY` names a code signing identity. Use a development identity for results that count: the ScanSnap check did.

## Before you use a scanner

- Quit every app that uses the scanner (Epson Scan 2, FastFoto, your own).
- `--scan` feeds all the paper that is loaded, on both sides. Load one or two sheets you don't mind losing. Nothing is saved.
- Don't force quit during a scan: the scanner stays stuck until it is switched off and on. Ctrl-C cancels and releases it.
- If the unsandboxed app fails, stop: the problem isn't the sandbox.

## Run

Start with the modes that don't touch USB, then do each device step with `unsandboxed` first and `sandboxed` second:

```bash
.build/probe/sandboxed.app/Contents/MacOS/SandboxProbe
.build/probe/sandboxed.app/Contents/MacOS/SandboxProbe --simulate
.build/probe/unsandboxed.app/Contents/MacOS/SandboxProbe --device
.build/probe/unsandboxed.app/Contents/MacOS/SandboxProbe --device --scan --start
```

For a held interface, keep it with one app and run the other with `--device` meanwhile:

```bash
.build/probe/unsandboxed.app/Contents/MacOS/SandboxProbe --device --hold 60
```

"IOUSBHost: claim and release the interface" gives the framework's own error code, because `USBTransport` reports every
failure there as "in use by another app". The code doesn't tell a sandbox refusal from a held interface: both are
`IOUSBHostErrorDomain 0xe00002c9`. The system log does (in zsh `log` alone is a builtin, so use the full path):

```bash
/usr/bin/log show --last 5m --predicate 'process == "SandboxProbe" AND eventMessage CONTAINS "with reason"'
```

- **Sandbox:** "IOServiceOpen failed", also while another app holds the interface.
- **Held by another app:** "Exclusive open of usb object failed".

## Results

FF-680W, firmware 18.60.SP14P2, USB, macOS 27.3.1 (26C91), 23 Dec 2026:

| Step | Unsandboxed | Sandboxed, with the USB entitlement |
|---|---|---|
| Enumerate | ok | ok |
| IOUSBHost: claim and release the interface | ok | refused, `0xe00002c9`, "IOServiceOpen failed" |
| Open, command mode, INFO | ok | refused |
| Status | ok, feeder empty | not reached |
| Release, then a fresh open | ok | not reached |
| Claim while the other app holds the interface | refused, `0xe00002c9`, "Exclusive open of usb object failed" | refused, `0xe00002c9`, "IOServiceOpen failed" |
| Duplex scan, 300 dpi | not run | not reached |
| Start after a fresh open | not run | not reached |

- Ad hoc and development signatures gave the same result, and so did running the sandboxed app first.
- No other process held the interface before the sandboxed runs, and the unsandboxed app worked straight after them.
- The scan and Start steps weren't run: the sandboxed app can't open the scanner, so there is nothing to compare.

The output has no serial number, addresses or images, so more results can be added here as printed.

The next step is to prove IOUSBLib (open, bulk transfers, cancelling an interrupt read) in this probe before anything
changes in the package.

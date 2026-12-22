# Sandbox probe

Does USB scanning work for a Mac app in the App Sandbox? This is one small app, signed twice: once as it is and once
with `com.apple.security.app-sandbox` and `com.apple.security.device.usb`. Run both on the same Mac and scanner and
compare. ScanSnip saw IOUSBHost refused in the sandbox and IOUSBLib work, with ScanSnap scanners on macOS 27.2. For the
FF-680W this is not known.

**Not run yet, in any mode:** both apps build and sign, and the command line is tested. There are no results.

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
failure there as "in use by another app". With ScanSnap hardware on macOS 27.2 a sandbox refusal came back as
`IOUSBHostErrorDomain 0xe00002c9`, which doesn't say why: the real reason, `0xe00002e2` (not permitted), was only in the
system log. So don't judge by the code alone. It is the sandbox if the unsandboxed app gets through the same step and no
other app has the scanner.

## Results

The output has no serial number, addresses or images. Record the macOS version, scanner firmware and connection
(which port, any hub), and both apps' rows:

| Step | Unsandboxed | Sandboxed |
|---|---|---|
| Enumerate | | |
| IOUSBHost: claim and release the interface | | |
| Open, command mode, INFO | | |
| Status | | |
| Duplex scan, 300 dpi | | |
| Release, then a fresh open | | |
| Start after a fresh open | | |
| Interface held by the other app | | |

If IOUSBHost does everything in the sandbox, publish that and stop. If it is refused, the next step is to prove
IOUSBLib (open, bulk transfers, cancelling an interrupt read) in this probe before anything changes in the package.

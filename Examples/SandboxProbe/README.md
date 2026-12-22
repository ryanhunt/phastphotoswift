# Sandbox probe

Does USB scanning work for a Mac app in the App Sandbox? This is one small app, signed twice: once as it is and once
with `com.apple.security.app-sandbox` and `com.apple.security.device.usb`. Run both on the same Mac and scanner and
compare.

**Result: not with IOUSBHost, but IOUSBLib works.** On macOS 27.3.1 the FF-680W works over USB from the unsandboxed app,
and macOS refuses IOUSBHost to the same program in the sandbox, even with the USB entitlement (23 Dec 2026,
[results](#results)). Through IOUSBLib the sandboxed app can open the scanner, send commands, cancel a Start read, release
it and open it again ([results](#iousblib-results)). ScanSnip saw the same with ScanSnap scanners on macOS 27.2, scans
included.

`USBTransport` now uses IOUSBLib in a sandboxed app and IOUSBHost elsewhere. From the sandboxed app it scanned both sides of
a stack, received a Start press, and answered commands while a Start read waited ([results](#usbtransport-results)).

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

Each app first prints which API `USBTransport` uses in it. `--device` also asks for `INFO` and status while a Start read
waits, then releases the scanner with the read pending. That needs no paper and no press.

"IOUSBHost: claim and release the interface" uses the framework directly and gives its own error code, because
`USBTransport` reports every IOUSBHost failure as "in use by another app". The sandboxed app expects the refusal there.
The code doesn't tell a sandbox refusal from a held interface: both are `IOUSBHostErrorDomain 0xe00002c9`. The system log
does (in zsh `log` alone is a builtin, so use the full path):

```bash
/usr/bin/log show --last 5m --predicate 'process == "SandboxProbe" AND eventMessage CONTAINS "with reason"'
```

- **Sandbox:** "IOServiceOpen failed", also while another app holds the interface.
- **Held by another app:** "Exclusive open of usb object failed".

### IOUSBLib

`--iousblib` is a mode of its own: it takes no other option and doesn't use IOUSBHost to talk to the scanner. It feeds no
paper. Don't press Start while it runs.

```bash
.build/probe/unsandboxed.app/Contents/MacOS/SandboxProbe --iousblib
.build/probe/sandboxed.app/Contents/MacOS/SandboxProbe --iousblib
```

For a held interface, keep it with `unsandboxed --device --hold 60` and run `--iousblib` from each app meanwhile.
IOUSBLib names a held interface itself, with `0xe00002c5` (exclusive access).

It does this, and prints one row for each step:

1. Open interface 0 with `IOCreatePlugInInterfaceForService` and `USBInterfaceOpen`.
2. Ask with `IMG ` whether another session left a scan running. If so, let the page finish, then send `CAN ` and `FIN `. If
   that fails, send nothing more.
3. `FS X`, `INFO`, `STAT`, `FIN `. Every transfer has a timeout of at most 5 s.
4. Queue an asynchronous read of one packet on the Start endpoint, leave it for 2 s, cancel it with `AbortPipe` and wait
   for its callback, which must say "aborted".
5. Close the interface, open it again, enter and leave command mode, and close it.

What it doesn't show:

- A command with a parameter block. The header and the block are written as separate transfers, but `INFO` and `STAT` have
  no block, so only the tests cover that.
- A real Start press, bulk transfers while the Start read waits, a scan, or unplugging the cable.

The C layer in `Sources/CIOUSBLib` is adapted from
[scansnipswift](https://github.com/ryanhunt/scansnipswift/tree/main/Sources/CScanSnipIOUSBLib). That one has no interrupt
read, and it clears stalled endpoints when it opens. This one doesn't, because an FF-680W that is mid-scan may take
nothing but scan commands.

## Results

### IOUSBHost results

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

### IOUSBLib results

FF-680W, firmware 18.60.SP14P2, USB, macOS 27.3.1 (26C91), 23 Dec 2026, development signature:

| Step | Unsandboxed | Sandboxed, with the USB entitlement |
|---|---|---|
| Enumerate | ok | ok |
| IOUSBLib: open interface 0 | ok, endpoints `0x01`, `0x82`, `0x83` | ok, endpoints `0x01`, `0x82`, `0x83` |
| No scan left running | ok, none | ok, none |
| Command mode (FS X) | ok | ok |
| INFO | ok | ok |
| Status | ok, feeder empty | ok, feeder empty |
| Leave command mode (FIN) | ok | ok |
| Arm a Start read and cancel it | ok, 8-byte read ended with "aborted" | ok, 8-byte read ended with "aborted" |
| Release | ok | ok |
| Open again | ok, command mode entered and left | ok, command mode entered and left |
| Open while the other app holds the interface | refused, `0xe00002c5` | refused, `0xe00002c5` |

- The whole run takes about 4 s. The unsandboxed app ran first.
- The interface was held through IOUSBHost by the unsandboxed app. IOUSBHost gives `0xe00002c9` for a held interface and for
  the sandbox's refusal, so only IOUSBLib tells an app that another program has the scanner.
- After the hold ended, the sandboxed app opened the scanner again.

### USBTransport results

`--device`, which goes through the package's `USBTransport`. FF-680W, firmware 18.60.SP14P2, USB, macOS 27.3.1 (26C91),
23 Dec 2026, development signature:

| Step | Unsandboxed, IOUSBHost | Sandboxed, IOUSBLib |
|---|---|---|
| Enumerate | ok | ok |
| IOUSBHost: claim and release the interface | ok | refused, `0xe00002c9`, as expected |
| Open, command mode, INFO | ok | ok |
| Status | ok, feeder empty | ok, feeder empty |
| Release, then a fresh open | ok | ok |
| INFO and status while a Start read waits | ok, the release ended the read | ok, the release ended the read |
| Duplex scan, 300 dpi | not run here | ok, 4 sides, 1.5 MB |
| Start press | not run here | ok, received |

Still to check in the sandboxed app: a scan begun by the Start press, a longer stack, 600 dpi, unplugging the cable during
a scan and during a Start wait, opening while another app holds the scanner, recovery from an interrupted scan, and a device
reset.

The output has no serial number, addresses or images, so results can be added here as printed.

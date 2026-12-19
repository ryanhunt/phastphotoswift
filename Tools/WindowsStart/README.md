# Windows Wi-Fi Start test receiver

This foreground Swift probe uses PhastPhotoProtocol and Winsock. It logs
button events for up to ten minutes per invocation. Only the explicit
`scan-once` mode acquires an image. The scanner retains its destination
after the process exits. Keep the Mac listener and Epson receivers closed
while testing. Use USB disconnected and a blank sheet.

In PowerShell at the repo root, substitute the current local and scanner
IPv4 addresses. Use the adapter that reaches the scanner.

```powershell
$pc = '192.0.2.20'
$scanner = '192.0.2.10'
swift run WindowsStart check $pc $scanner
swift run WindowsStart listen $pc $scanner
```

Both modes bind TCP and UDP 2968. Check reads the pairing and exits.
Listen requires the stored bytes to match `PhastPhotoWin01`. If intentionally
replacing another destination, use `swift run WindowsStart pair $pc $scanner`
instead. This saves the previous raw name locally under
`%LOCALAPPDATA%\PhastPhoto\WiFiStartCapture\previous-<uuid>.bin`, writes the
new name once, reads it back and listens. The tool does not auto-restore.
Keep backups private. The name is fixed for this single-PC test, so do not
run multiple copies on different machines.

For a physical scan test with the pairing already verified, **load only one
blank sheet** and run `swift run WindowsStart scan-once $pc $scanner`. This
checks the model and feeder over TCP 1865, then releases the scanner. Wait
for READY and press Start once. The probe handles JobList then PushScan
within 30 seconds of the announcement and requests a 300 dpi front-side scan. It
saves a unique JPEG under `%LOCALAPPDATA%\PhastPhoto\StartTests` and
keeps answering callbacks for 65 seconds after the attempt. No automatic
retry occurs. The stop request comes after the first image arrives. In the
hardware test three sheets advanced from a stack but only one image was saved.

## FF-680W hardware result

Starting acquisition directly after JobList produced INVD on the first IMG
and zero pages. The following sequence worked with the same Windows pairing.
See the independent [job control reference](https://github.com/mtheuma/epson2paperless/blob/main/docs/PROTOCOL-REFERENCE.md#job-control-netscanmonitor-v3)
and [Swift implementation](Acquisition.swift).

1. On JobList, open a separate TCP 1865 IS session, lock for 30 seconds,
   send JOBW with the temporary job record and expect an empty reply.
   Unlock and disconnect before sending JobListResponse on TCP 2968.
2. On PushScan, repeat on a fresh connection using JOBR with an eight-byte
   reply. Both job commands use type 0x2300 and reply type 0xA300 with
   the usual request and expected reply lengths before the command.
   Unlock, disconnect and send PushScanResponse.
3. Start a fresh ScannerSession in parallel with the button listener.
   The first image arrived about eight seconds after the announcement.
   Close the session, release the lock and answer ScanEnd on port 2968.

Look for scanner UDP, replies, inbound TCP, JobList, PushScan and ScanEnd.
JobList alone demonstrates routing but does not confirm a scan request.
This test handles only the captured FF-680W message layout.
See [wire details](../../docs/WIFI-START-PROTOCOL.md).

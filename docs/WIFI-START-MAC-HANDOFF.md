# FF-680W Wi-Fi Start handoff to macOS

**Mac update.** The [standalone Mac receiver](#standalone-mac-receiver) completed a duplex batch
from one physical press without receiving NetScan multicast. See the
[current commands](DEVELOPER-GUIDE.md#the-scan-button-over-wi-fi). The Windows instructions below
record the original investigation.

**Windows verified a physical Start press through to a decoded JPEG and ScanEnd.**
The missing step after discovery was job control on TCP 1865. On the Mac,
first establish whether the scanner's multicast reaches the process. Then
complete each job-control exchange **before** acknowledging the corresponding
SOAP request. Keep the Mac listener and its existing tests. The Windows probe
is a small hardware reference, not a replacement for that listener.

## What we established on Windows

| Experiment | Result |
|---|---|
| Passive Windows multicast membership, scanner paired to Mac, Mac listener off | Three scanner announcements within 0.5 ms, no scanner IGMP, no visible reply or TCP. Blue then orange. About nine seconds of follow-up. This confirms transmission to Windows only. |
| Swift pairing on Windows | Saved the previous destination privately, wrote a synthetic receiver name with SNMP, verified the echo and independent GET, and verified again after restarting the receiver. The physical button reached the Swift TCP listener. |
| SOAP JobList OK alone | Blue flashing. No PushScan, even when the scanner closed TCP first. |
| Start acquisition directly after answering JobList | Lock, INFO, STAT and PARA worked. TRDT was sent. The first IMG returned INVD and the scan delivered zero pages. |
| JOBW before JobListResponse, JOBR before PushScanResponse, then normal acquisition | One readable front-side JPEG and a complete ScanEnd exchange. No FastFoto or Epson Event Manager needed. |

**The scanner was left registered to the Windows test receiver.** On the
Mac, read the current name first. With the Windows receiver stopped, either
advertise the same stored name verbatim for a temporary comparison or obtain
permission to replace it with the Mac name and verify by GET. Do not run
two listeners advertising the same name. Keep backups private.

## Porting checklist

1. Preserve any uncommitted Mac work before integrating this branch. The Mac
   implementation described below was local to that checkout. Reuse its
   pairing, multicast and SOAP parsing, including its duplicate protection.
   [Wire details](WIFI-START-PROTOCOL.md) cover the OID, announcement and HTTP
   bodies. The portable [pairing encoder](../Sources/PhastPhotoProtocol/WindowsPairing.swift)
   shows the one binding tested. The 14-byte previous name and 15-byte test
   name both read back. Avoid padding, truncation and case changes.
2. Bind UDP 2968 and join `239.255.255.253` on the actual scanner-facing IPv4
   interface. Listen on TCP 2968 before replying. Log received datagrams
   **before** parser filtering and count rejected frames. Compare with a
   simultaneous capture on that Mac interface. Local loopback delivery alone
   cannot establish scanner delivery. If nothing reaches the interface,
   investigate interface choice and multicast forwarding. If packets reach
   the interface but the app sees none, check membership, socket ownership
   and app network permissions. JOBW cannot fix missing multicast.
3. Answer the three duplicate announcements as one burst. Use the bound
   interface address, exact stored ClientName, v3 attributes and full transaction
   ID. Send unicast from one ephemeral UDP port to scanner port 2968. The test
   sent three replies about 500 ms apart. The first TCP callback may arrive
   before the last reply. Keep both paths active.
4. Implement the two short exchanges below. Map JobList to `.writeJob` and
   PushScan with JobNumberIn 0 to `.readJob`. Use the configured scanner
   endpoint, never a destination chosen from untrusted XML. Serialize scanner
   ownership and reject out-of-order requests. Keep the workflow alive across
   separate HTTP connections. Only admit one acquisition per accepted job.
5. After sending PushScanResponse, enqueue acquisition once in a separate
   task. Use `ScannerSession.withSession(transport: NetworkTransport(host: host),
   requiredModel: "FF-680W")` and the existing scan pipeline. Keep answering
   callbacks while the task runs. Acknowledge ScanEnd without another job
   command. Let the scanner close each HTTP connection, with a bounded wait.
   Handle cancellation, timeouts and duplicate requests without leaking a
   lock or starting a second scan.

## Short exchanges on TCP 1865

Use [FF680WJobControl](../Sources/PhastPhotoProtocol/FF680WJobControl.swift)
directly. It builds complete IS requests. See the [byte tests](../Tests/PhastPhotoProtocolTests/FF680WJobControlTests.swift)
and [Windows transport](../Tools/WindowsStart/Acquisition.swift). For each
step use a **fresh plain TCP connection**. This is what worked on this unit.
The earlier button captures excluded 1865. The packet layout comes from the
independent [epson2paperless reference](https://github.com/mtheuma/epson2paperless/blob/main/docs/PROTOCOL-REFERENCE.md#job-control-netscanmonitor-v3)
and was validated through the Windows receiver on hardware.

| Order | Host action | Expected scanner reply |
|---|---|---|
| 1 | Connect and read the welcome | IS type `0x8000` |
| 2 | Send `FF680WJobControl.lock`, type `0x2100`, payload `01 A0 04 00 00 00 1E` (30 s) | `0xA100`, one byte `06` |
| 3 | Send `step.request` once, type `0x2300` | `0xA300`, exactly `step.replyLength` bytes |
| 4 | Send `ISPacket.unlock()` and close after the reply | `0xA101`, empty |
| 5 | On the still-open inbound TCP 2968 connection, send the operation's OK response | Scanner closes that connection |

The 12-byte IS header precedes two big-endian UInt32 values for command
length and expected reply length, then the command itself. JOBW has a
50-byte command including the fixed temporary job record, 58-byte payload,
70-byte packet and zero reply bytes. JOBR has just the four ASCII command
bytes, 12-byte payload, 24-byte packet and eight reply bytes. The probe
checked the reply length without interpreting those eight bytes.

On macOS, add a helper alongside the framing methods in
[NetworkTransport.swift](../Sources/PhastPhotoScanner/NetworkTransport.swift).
Reuse its connection setup, send and receivePacket helpers with bounded reads.
Do not call `transfer` for a job packet. It wraps the bytes again as type
`0x2000`. Do not enter ESC/I-2 command mode on either short connection.
Release a claimed lock on failure when the stream is still usable, always
close, and withhold success if the job reply is invalid. The normal image
session retains its own lock settings and command mode.

## Hardware acceptance test

Use **one expendable sheet only**. The probe requests 300 dpi simplex and
calls `stopAfterCurrentPrint()` when the first image arrives. Three sheets
advanced from a stack during testing and only one JPEG was saved. For a batch
remove that stop and give each page its own output path. Verify page counts
and both sides independently before using originals.

Approximate elapsed times from the first scanner announcement, from Swift
logs with one-second resolution:

| Elapsed | Expected observation |
|---|---|
| 0 s | UDP announcement burst and replies |
| +1 s | JobList, JOBW acknowledged, unlock, JobListResponse |
| +2 s | PushScan, JOBR acknowledged, unlock, PushScanResponse, Start event and a fresh acquisition lock |
| +2 to +8 s | INFO, STAT, PARA, TRDT and repeated IMG requests |
| +8 s | Saved one JPEG, requested stop between prints, FIN and unlock |
| +9 s | ScanEndResponse and clean TCP close |

These are observations, not sleep intervals. The receiver also performed a
separate readiness check before arming. No timing dependency on it was tested.
For a Mac regression test, mock both short connections and verify the order
relative to the SOAP replies. Cover fragmented packets, bad reply type or
length, lock refusal, duplicate PushScan, missing ScanEnd and cancellation.
Keep machine-specific logs, packet files and scans outside Git.

## Mac follow-up after integrating the Windows job sequence

On 19 December 2026 (macOS 27.2.1), a loopback replay with a simulated scanner exercised
the Mac CLI from the pairing GET through ScanEnd. It used an unprivileged SNMP test port.
Three announcements yielded one burst of three replies from one ephemeral port. The two
short locks ended before their respective OK responses. A third lock covered three
synthetic duplex sheets, saved as six distinct files.

For a physical press with the Windows receiver stopped, both the Swift listener and an
independent BSD socket joined the NetScan group on the Mac's scanner-facing Wi-Fi interface.
A local TTL-zero multicast test had reached both receivers. The actual press flashed blue,
then lit the orange warning and briefly flashed Wi-Fi. Neither process received a UDP
datagram from the scanner. No TCP callback arrived or acquisition began. The Mac firewall
was off, the pairing GET still succeeded and a subsequent TCP 1865 status check reported
ready. This run left the existing pairing in place.

For a second press the Swift receiver remained armed. A simultaneous non-promiscuous
`tcpdump` on the scanner-facing Wi-Fi interface captured zero packets matching
`udp dst port 2968 and dst host 239.255.255.253`. The lights again went blue, then orange.
The listener received nothing and the pairing GET still worked. Neither attempt reached
job control.

On a third press, a simultaneous passive Windows Wi-Fi capture saw three scanner
`02 06` announcements spanning about 307 ms. Neither Mac receiver saw one. The PC
then sent a 16-byte test message to the Mac by unicast and three copies to the
NetScan multicast group. The Mac received and acknowledged unicast. Both Mac
receivers missed all three multicast copies. This reproduces the delivery problem
independently of Epson's protocol. The exact point of loss is still unknown.
The [passive Mac command](DEVELOPER-GUIDE.md#the-scan-button-over-wi-fi)
checks delivery independently of the pairing and job exchanges.

### Isolating job control from multicast delivery

For a hardware check only, the PC forwarded the current 16-bit transaction counter
over unicast after observing a real Start press. A private diagnostic build on the
Mac inserted the counter into a synthetic announcement matching the captured format
and fed it through the normal parser. The Mac read the existing pairing, advertised
itself, served TCP callbacks and acquired the images. The PC handled no job commands
or images. At this stage the standard Mac command still required direct multicast reception.

The first attempt reached JobList, then the listener exited with connection refused.
On the next press, tracing confirmed that the third UDP send returned
`ECONNREFUSED` after the scanner had opened its first TCP connection. Ending only
the redundant UDP retries let the Mac complete JOBW, JOBR, a 300 dpi duplex scan
and ScanEnd. ImageIO decoded both JPEGs. Keep first-send failures visible.

A further single press with two sheets in the feeder completed one JobList and
PushScan sequence, one acquisition and one ScanEnd. Both sheets fed. The Mac
wrote four distinct document JPEGs and ImageIO decoded each front and back.
The third UDP reply was again refused. The two hardware runs verify the Mac
workflow from the discovery response onwards. Direct scanner-to-Mac multicast
remains unresolved on this Wi-Fi network.

### Standalone Mac receiver

The Mac missed NetScan announcements on both 6 GHz and 2.4 GHz. Enabling multicast-to-unicast
on the 2.4 GHz network did not restore them. Independent listeners received remote mDNS traffic
but saw neither NetScan nor SSDP during the observation period. This narrows the failure to
delivery before application parsing. It does not distinguish access point forwarding from
receive filtering on the Mac.

The FF-680W exposed its temporary UDP 2968 listener through a [read-only SNMP
query](PROTOCOL.md#wi-fi-start-ff-680w). That lets the Mac time its unicast discovery replies.
In a hardware check, the scanner ignored a wrong transaction ID and accepted the matching one
during the same press. The ordinary Mac CLI then scanned one duplex sheet without a saved hint.
After a fresh launch with the saved hint, one Start press fed two sheets, completed one JobList,
one PushScan and one ScanEnd, and saved four distinct JPEGs. ImageIO decoded all six sides across
the two jobs. Both runs used the direct fallback on 2.4 GHz, with no PC relay or pairing change.
Recovery across multiple windows of IDs is covered by unit tests.

## Original Mac observations and request to Windows

The following is the historical request, completed before switching pairing
to the Windows Swift receiver.

### Passive comparison request

> Read this file and [the Windows Wi-Fi Start runbook](WINDOWS-WIFI-START-CAPTURE.md).
> With Epson Event Manager and FastFoto closed on Windows and the scanner still paired
> to the Mac, run one passive capture using the scanner's current IPv4 address.
> Join the NetScan multicast group on the Windows adapter as described below.
> Tell me when to make one short Start press. Report whether the PC received UDP
> `02 06` from the scanner and, if visible, whether anything answered or connected
> on port 2968. Record relative times, packet counts and the scanner's lights.
> Preserve the pairing. Keep the raw capture and real addresses on the PC.

## What the Mac test established

December 19, 2026, FF-680W, USB disconnected.

- [Astra's Windows traces](WIFI-START-PROTOCOL.md) showed that the scanner sent its
  multicast announcement even when paired elsewhere. After pairing with Windows,
  it completed the three TCP exchanges for JobList, PushScan and ScanEnd.
- The Mac implementation now validates the announcement's length-prefixed fields,
  echoes the full 16-bit transaction ID, and returns the corresponding SOAP
  response for each request. All 375 Swift tests passed, including a TCP loopback
  replay with a fragmented request and a duplicate PushScan. The code changes
  are in the Mac checkout.
- The first physical test still flashed blue and then orange. With permission,
  the previous destination was backed up privately and the scanner was registered
  to the Mac. An SNMP read verified the new name. Another Start press had the same
  result. After a normal power cycle, a second read verified that the Mac pairing
  and scanner address had persisted. Start still flashed blue and then orange.
- The Mac listener received a local multicast test datagram on the NetScan group.
  It saw no announcement or TCP job from the scanner in those Start attempts.
  No sheet fed. This leaves the scanner-to-Mac network path unverified.

## Run one passive comparison

1. Leave USB disconnected and the scanner paired to the Mac. Keep Epson's Windows
   receiver closed. Avoid Epson setup, pairing commands and firewall changes.
   A Mac listener may run during this capture. If it is stopped, the Windows PC
   can still test whether it receives the scanner's announcement.
2. Follow [the multicast subscription step](WINDOWS-WIFI-START-CAPTURE.md#optional-multicast-subscription-on-the-windows-adapter)
   on the Windows adapter. The subscription joins `239.255.255.253` and sends no
   Epson reply. Start the [Wireshark or TShark capture](WINDOWS-WIFI-START-CAPTURE.md#record-one-start-press)
   on the same adapter before anyone presses Start.
3. With Wi-Fi and ready lights steady and a blank sheet loaded, record 10 seconds
   of idle traffic, one short Start press and at least 15 seconds afterward. Save
   this run separately from the prior Windows traces. Leave the multicast
   subscription open until capture stops.
4. Check packets from the scanner to `239.255.255.253:2968` for UDP payload
   `02 06`. Count announcements, note the first one's timing relative to the
   press and report any scanner-originated IGMP separately. The Windows PC's own
   IGMP from joining the group is not a scanner event.

If Windows sees the announcement while the Mac listener is armed and quiet,
the scanner sent it and we should investigate delivery to the Mac. If Windows
also sees nothing, check adapter visibility and the scanner address using the
[runbook's separate TCP probe](WINDOWS-WIFI-START-CAPTURE.md#if-you-see-no-announcement).
A capture on a second host cannot rule out unicast between the scanner and the Mac.

Keep the pcapng and working notes in the private capture folder in the runbook.
Report only directions, ports, message types, counts, relative times and light
behavior. Omit real addresses, names, identifiers and payloads from the repository.

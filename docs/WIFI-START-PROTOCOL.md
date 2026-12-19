# Wi-Fi pairing and Start on the FF-680W

**Implementation update:** The [Windows Swift test and Mac porting guide](WIFI-START-MAC-HANDOFF.md)
adds the two TCP 1865 job exchanges omitted by the original capture filter.
Complete JOBW before answering JobList and JOBR before answering PushScan.
Then open a fresh image session. A SOAP-only implementation stalled at JobList.

Windows FastFoto and Epson Event Manager, 2026-12-19. USB was disconnected.
**Pairing stores a client name.** The PC advertised its name and current IPv4
address in both Start runs. Only after FastFoto wrote that name to the scanner
did the scanner open TCP connections to the PC. A UDP reply alone does not
demonstrate that the button works.

This is one scanner and one successful switch. Matching by name explains the
observations, but case folding, collision handling and address caching are untested.
The [capture runbook](WINDOWS-WIFI-START-CAPTURE.md) covers passive Start tests.
The middle run below deliberately replaced the paired host with permission.
Keep traces, custom communities, device identifiers and actual client names local.
Frame numbers restart in each capture. Start timings are relative to the first
announcement, not the physical press. Times are approximate.

## What changed across the three runs

| Capture | Frames | Evidence |
|---|---:|---|
| Start while paired elsewhere | 17 | 8 IGMP, 6 UDP, 3 ARP. Blue light then yellow warning. No TCP 2968 visible at the PC. |
| FastFoto pairing and rediscovery | 79 | Scanner-specific filter. The UI changed from “Another computer” to “This computer”. The scanner returned the new name on a fresh read. |
| Start after pairing | 50 | 5 IGMP, 6 UDP, 39 TCP. FastFoto opened on the PC. Three inbound connections completed successfully. |

Neither Start trace showed scanner-originated IGMP. In the first, frames 7–9
were three announcements with sequence 04 within 1 ms. Frames 10–12 were PC
replies at +103, +607 and +1122 ms. The scanner answered the PC's ARP at
+5.132 s and asked for the paired host at +16.283 s. Local name resolution
and the later pairing read support that identification. This PC could not
observe arbitrary unicast to the paired host or establish whether its app was listening.

## Pair once, explicitly

FastFoto → Settings → Scanner Settings → Change → select the network scanner →
OK → confirm replacing the destination. Reopening Change verified the result.
Discovery included UDP 3289 and service-location traffic on UDP 427. The filter
could miss outbound broadcasts. The observed write was SNMPv1 over UDP 161.

| Frames | Operation | Result |
|---|---|---|
| 10/11, 13/14, 15/16 | GET `1.3.6.1.4.1.1248.1.1.3.1.10.2.5.0` | Previous paired name, OCTET STRING |
| 25/26, 33/34 | GET `1.3.6.1.4.1.1248.1.1.3.1.30.1.3.0` | INTEGER 2 both times. Purpose and necessity unknown. |
| 35/36 | SET the first OID at +21.576 s from setup frame 1 | One binding containing the PC name. Response echoed it with error status 0 after 26 ms. |
| 44/45, 46/47 | GET the first OID again | New name at +24.883 s and again at +24.922 s. |

Both names in the FastFoto setup trace were 15 ASCII bytes. The previous one ended in a literal
period. Neither had a NUL terminator. The write contained no IP address.
Preserve bytes exactly. Do not infer a universal length, trim periods or invent
padding. For initial hardware validation use a stable, unique 15-byte ASCII
name such as `PhotoReceiver01` and reuse it verbatim in ClientName.

Use **`epson` (lowercase)** for FF-680W pairing GET, SET and readback.
FastFoto used it in setup frame 35 for the pairing OID above and in the
corresponding reads. The independent
[epson2paperless pairing guide](https://github.com/mtheuma/epson2paperless#button-only-scanner-pairing)
documents the same community and OID for both operations. This is a known
pairing default for this model, not a guarantee for every Epson device.

Pass `SNMP.defaultPairingCommunity` explicitly to the pairing client. Leave
health reads on their existing `public` default. Allow a local override and
keep it out of logs and fixtures. SNMPv1 sends the community in cleartext.

### Swift integration

* [SNMP.swift](../Sources/PhastPhotoProtocol/SNMP.swift) decodes v1
  responses. Its request builder encodes NULL values for reads. The dedicated
  [pairing encoder](../Sources/PhastPhotoProtocol/WindowsPairing.swift) uses
  SetRequest (BER tag `0xA3`), version INTEGER 0, community
  OCTET STRING, request ID, zero error status and index, then a sequence of
  one varbind sequence containing the pairing OID and OCTET STRING (`0x04`).
  Keep the existing GET and GETNEXT paths read-only.
* [ScannerHealthReader.swift](../Sources/PhastPhotoScanner/ScannerHealthReader.swift)
  contains the UDP client and request correlation. The current exchange API takes
  OIDs only. Give pairing a separate write path. Verify peer, community, response
  PDU (`0xA2`), request ID, zero status/index, OID and echoed bytes. GET again
  before reporting success. On timeout, read back before considering another write.
* Read first. If the name already matches, skip the write. Show the existing
  destination locally and require explicit replacement before changing it.
  Preserve the old bytes privately for an explicit restore. Discovery, app launch
  and pressing Start should never silently claim a scanner.

## UDP discovery and reply

Join `239.255.255.253` on the interface reaching the scanner and listen on UDP
2968. Have the TCP 2968 listener ready before replying. The scanner sent from
UDP 2968 to multicast port 2968. Windows replied **unicast** from one ephemeral
port per burst to the scanner's UDP 2968. The strings below are reconstructed
templates. Offsets are zero-based UDP payload offsets. Integers are big-endian.

| Offset | Announcement, 102 bytes | Reply, 113 bytes in these runs |
|---|---|---|
| 0, 1 | Version 2, function 6 | Version 2, function 7 |
| 2–4 | 24-bit total length including header | Recompute from serialized bytes |
| 5–6 | Flags `0x2000` | Zero |
| 7–9 | Extension offset zero | Zero |
| 10–11 | Transaction ID `0x0004` then `0x0005` across runs | Echo both bytes. Only the low byte varied here. |
| 12–15 | 16-bit length 2 then ASCII `en` | Same |
| 16–17 | Empty previous responder list | Error code zero |
| 18 onward | Length-prefixed fields below | 16-bit attribute byte count, attributes, one zero byte for auth block count |

Announcement fields starting at offset 18, each prefixed by a 16-bit byte count:

1. `service:NetScanMonitor-agent` (28)
2. `PID 016B` (8)
3. `Ver,ClientName,IPAddress,EventPort,Group` (40)
4. Empty field (0)

Reply attributes begin at offset 20. Substitute the paired name and the PC's
current dotted-decimal IPv4 on that interface. Use ASCII with no spaces between
attributes, no line break and no string terminator. The final zero is separate.

```text
(Ver=3.0),(ClientName=<name>),(IPAddress=<ipv4>),(EventPort=2968),(Group=0)
```

For a synthetic test, `PhotoReceiver01` and `192.0.2.123` give 89 attribute
bytes and 110 total bytes. Compute lengths, including when the IP changes.
The captured attributes were 92 bytes. Check every length before slicing.
Group duplicate announcements by scanner and transaction ID over a short window.
Windows sent one burst of three matching replies about 500 ms apart, even as TCP
started. Treat this as observed timing, not a proven retry requirement.

## TCP 2968 button exchange

After pairing, frames 1–3 contained sequence 05 and frames 4, 5, 10 echoed it
at +5, +511 and +1013 ms. The scanner initiated three separate connections.
Each received SYN/ACK and closed normally. Windows returned HTTP 200 and XML
`StatusOut` equal to `OK` on all three.

| Operation | SYN frame / time | Header + body frames | Body time | Reply frame / time | Request / response body bytes |
|---|---|---|---|---|---|
| JobList | 6 / 0.973 s | 9 + 12 | 1.048 s | 14 / 1.558 s | 398 / 378 |
| PushScan | 20 / 2.014 s | 23 + 25 | 2.091 s | 27 / 5.131 s | 344 / 276 |
| ScanEnd | 33 / 39.795 s | 36 + 38 | 39.861 s | 40 / 40.360 s | 314 / 274 |

**All three requests use the same path.** Dispatch on the SOAP Body child.
Read through CRLF CRLF, then exactly Content-Length bytes. Handle fragmentation
and coalescing. Bound header/body sizes and timeouts. The observed header blocks
were 173 bytes for requests and 224 for replies. Do not depend on those sizes.
These templates omit the final blank line and body. Echo the request's x-uid
(1, 2, 3 respectively). The spaces before response colons were present on the wire.

```text
POST /PushScan HTTP/1.0
Content-Type: application/octet-stream
Content-Length: <bodyBytes>
x-protocol-name: Epson Network Service Protocol
x-protocol-version: 3.00
x-uid: <uid>
```

```text
HTTP/1.0 200 OK
Server : Epson Net Scan Monitor/2.0
Content-Type : application/octet-stream
Content-Length : <bodyBytes>
x-protocol-name : Epson Network Service Protocol
x-protocol-version : 3.00
x-uid : <uid>
x-status : 0001
```

Use SOAP 1.2 with the Epson operation namespace. The following example shows
the successful JobList response. Windows used CRLF including after the last line.
Count encoded body bytes after formatting.

```xml
<?xml version="1.0" ?>
<s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope">
  <s:Body>
    <p:JobListResponse xmlns:p="http://schema.epson.net/EpsonNet/Scan/2004/pushscan">
      <StatusOut>OK</StatusOut>
      <CapabilityOut>OfficeFormat</CapabilityOut>
      <CapabilityOut>PanelData=0110</CapabilityOut>
    </p:JobListResponse>
  </s:Body>
</s:Envelope>
```

Request operations use the same namespaces. Each starts with unqualified
`ProductNameIn` (`PID 016B`), `IPAddressIn` (scanner IPv4 as eight uppercase
hex digits in network order), and `MACAddressIn` (12 uppercase hex digits, no
separators), in order. Remaining fields and responses:

| Body child | Additional input | Response child and contents |
|---|---|---|
| JobList | Two CapabilityIn elements, OfficeFormat then PanelData=0110 | JobListResponse as above. No job array observed. |
| PushScan | JobNumberIn = 0 | PushScanResponse with StatusOut only |
| ScanEnd | None | ScanEndResponse with StatusOut only |

### Receiver and tests on macOS

Keep the codecs in PhastPhotoProtocol and the listener lifecycle in
PhastPhotoScanner. Bind on the selected LAN interface, check the scanner peer
and expected identity, and surface port conflicts with other event listeners.
Use namespace-aware XML parsing without external entities. Keep job state across
connections. Only an accepted PushScan should enqueue one scan. Suppress duplicates
while busy and release state on ScanEnd or timeout. Do not use x-uid alone as a
permanent job ID. The trace gives no busy/error contract or mandatory delay.

Test with generated data: round-trip a SET and mismatch readback, vary UDP ID
and address length, truncate fields, split HTTP at every boundary, and replay
all three operations plus a duplicate PushScan. Expect one scan event. For a
hardware check, use a blank sheet and verify readback, advertisement, inbound
connections and app callback separately.

The Start filters excluded TCP 1865. These results verify button delivery only.
Use the existing [network transport](../Sources/PhastPhotoScanner/NetworkTransport.swift)
for image acquisition. The exact point at which FastFoto began acquisition
relative to the PushScan response, sheet feed and image completion remain unverified.

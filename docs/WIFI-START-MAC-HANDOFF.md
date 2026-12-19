# FF-680W Wi-Fi Start follow-up for Windows

## Handoff for Astra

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

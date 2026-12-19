# Capture the FF-680W Wi-Fi Start button on Windows

See [Wi-Fi pairing and Start on the FF-680W](WIFI-START-PROTOCOL.md) for the three
Windows traces, the pairing change, and the Swift implementation notes.

Capture one physical Start press and find the first packet it causes. Preserve the scanner's existing pairing.
This run uses the PC's Wi-Fi or Ethernet adapter with Wireshark and Npcap. No Swift build or USBPcap is needed.
Keep raw captures and notes outside the checkout.

## Set up the PC and scanner

1. Unplug the scanner's USB cable and leave its Wi-Fi connected. Epson gives USB priority when USB and Wi-Fi
   are both connected. Put the Windows PC on the scanner's local network. Leave the adapter in its normal
   connected mode with **Monitor mode** off.
   [Epson's button instructions](https://epson.com/faq/SPT_B11B237201~faq-0000603-ff680w) ·
   [Wireshark's Windows Wi-Fi capture notes](https://wiki.wireshark.org/CaptureSetup/WLAN)
2. Use the scanner's current IPv4 address from the Epson discovery list or the router. Reading the list is
   enough. Avoid **Change**, **Add**, **Pair** and confirmation buttons in Epson setup. If the app asks to
   pair this PC, cancel. Leave scanner settings and its stored destination untouched.
3. Open Wireshark. If it is missing, install it from the official [Wireshark download page](https://www.wireshark.org/download.html)
   with Npcap. If Npcap was installed for administrators only, use an elevated Wireshark or PowerShell window for
   the capture. Leave firewall rules and Epson services as they are. Record which Epson apps and event listeners
   are already running on the PC or Mac so you know which host might answer.
4. Let any running scan finish. Load one blank or expendable sheet and wait for the scanner's Wi-Fi and
   ready lights to settle.

The addresses in this guide are examples. Substitute the scanner's actual address only in the local
capture commands and filters.

## Record one Start press

In Wireshark, open **Capture → Options**. Select the adapter that reaches the scanner. Use **Wi-Fi** if the
PC is on Wi-Fi, or its active **Ethernet** adapter if the PC is wired to the same LAN. Use this **capture
filter**, with the scanner's IPv4 address in place of `192.0.2.10`:

```text
igmp or (host 192.0.2.10 and (arp or udp port 2968 or tcp port 2968))
```

Start the capture. Wait 10 seconds at idle, note the local time, and give **Start one short press**. Record the
lights, whether the sheet fed, and whether Epson software reacted. If the press only woke the scanner,
wait until it is ready, note the time, and press Start a second time. Leave the capture running for
at least 15 seconds after the last press. Stop it and save it as `run1-wifi-start.pcapng` under
`%LOCALAPPDATA%\PhastPhoto\WiFiStartCapture`. Create the folder if needed.

### PowerShell alternative for Astra

Run from any directory. Read the adapter list first, then fill in the scanner address and adapter number.
The same PowerShell window retains the variables for analysis below.

```powershell
$tshark = Join-Path $env:ProgramFiles 'Wireshark\tshark.exe'
& $tshark -D
$scanner = '192.0.2.10'   # Replace with the scanner's current IPv4.
$adapter = 1             # Replace with the number from tshark -D.
$captureDir = Join-Path $env:LOCALAPPDATA 'PhastPhoto\WiFiStartCapture'
New-Item -ItemType Directory -Path $captureDir -Force | Out-Null
$filter = "igmp or (host $scanner and (arp or udp port 2968 or tcp port 2968))"
$pcap = Join-Path $captureDir ("wifi-start-{0:yyyyMMdd-HHmmss}.pcapng" -f (Get-Date))
& $tshark -i $adapter -f $filter -a duration:75 -w $pcap
```

The agent should tell the person when the capture is running and ask them to press Start after the
10-second idle interval. Keep a separate note of the press times and lights. Use a fresh file for each run.

## Read the result

Display `igmp || arp || udp.port == 2968 || tcp.port == 2968` in Wireshark. To see just the
multicast announcements from the scanner, use its actual address in this display filter:

```text
ip.src == 192.0.2.10 && ip.dst == 239.255.255.253 && udp.dstport == 2968
```

For each press, check for these packets in order on a working FF-680W. Start with the seconds immediately
after the press, and compare with the idle interval.
[FF-680W protocol reference](https://github.com/mtheuma/epson2paperless/blob/main/docs/PROTOCOL-REFERENCE.md#discovery-and-keepalive-udp-multicast) ·
[Working FF-680W trace](https://github.com/mtheuma/epson2paperless/issues/169#issuecomment-5747834429)

| Traffic | What to record |
|---|---|
| Scanner → `239.255.255.253:2968` UDP | An announcement begins `02 06`. Record its time, length and the sequence byte at offset 11 in the UDP payload. The scanner can send duplicate copies with the same sequence. |
| Receiver → scanner UDP 2968 | A keepalive begins `02 07`. Was there a reply and did it echo the sequence? Compare the advertised receiver with the expected computer locally. |
| Scanner → receiver TCP 2968 | Did a SYN get a SYN/ACK, a reset or silence? If there is a connection, use **Follow → TCP Stream** to identify `JobList`, `PushScan` and `ScanEnd`, and record whether each response was `OK` or `ERROR`. Epson's headers can show up as raw TCP text. |

The first run excludes TCP 1865, which carries the separate job-control exchange and scan image data. If
only multicast is visible on a PC that isn't the destination, that alone is useful. A normal Windows
capture can see multicast delivered to the PC and the PC's own unicast traffic. It usually can't see
unicast between the scanner and a Mac, even on the same Wi-Fi. Use the existing paired computer as the
capture host or capture at the access point or a mirrored LAN port if that traffic is needed. Keep the
existing pairing in each case. [Wireshark capture visibility](https://wiki.wireshark.org/CaptureSetup/WLAN)

For a local timeline in PowerShell, use the capture path from the command above or assign `$pcap` to
the file saved by Wireshark:

```powershell
$fields = 'frame.number', 'frame.time_relative', 'ip.src', 'ip.dst', 'udp.srcport', 'udp.dstport', 'tcp.srcport', 'tcp.dstport', 'tcp.flags', 'frame.len'
$fieldArgs = foreach ($field in $fields) { '-e'; $field }
& $tshark -r $pcap -Y 'igmp || arp || udp.port == 2968 || tcp.port == 2968' -T fields -E header=y @fieldArgs
```

## If you see no announcement

1. Check the adapter and address. In PowerShell, `Test-NetConnection -ComputerName $scanner -Port 1865`
   reports which interface reaches the scanner and whether it can connect. This check sends no scan command.
   Use a separate short capture with `host 192.0.2.10 and tcp port 1865` while running that probe to
   check that you can see scanner traffic on the chosen adapter. Keep actual scans stopped during the probe.
2. Look for an IGMP report from the scanner near the press. A report shows group membership activity. It
   doesn't confirm that the scanner sent a NetScanMonitor announcement. If announcements are missing, try one
   short repeat with a local multicast subscription as described below.
3. If you still see no UDP announcement, capture from before a normal power cycle with USB disconnected,
   then press Start after the scanner has rejoined Wi-Fi. Use the Power button alone. Recheck the address
   after startup. If you suspect a different port, do one short run with the broader capture filter
   `igmp or (host 192.0.2.10 and not (tcp port 1865 or udp port 161 or tcp port 80 or tcp port 443))`.
   A quiet Windows capture can mean the scanner sent nothing visible to this PC. It cannot rule out
   unicast to a different computer.

### Optional multicast subscription on the Windows adapter

Use a second PowerShell window before the repeat. Substitute the **Windows adapter's** IPv4 address.
This holds an IPv4 multicast membership on an ephemeral UDP port. It sends no Epson reply, keeps TCP and
UDP 2968 available for existing software, and makes no changes to the scanner. Wireshark still captures
UDP 2968 on the adapter. Leave the subscription open until the repeat ends, then press Enter to release it.
[Microsoft UDP multicast API](https://learn.microsoft.com/en-us/dotnet/api/system.net.sockets.udpclient.joinmulticastgroup)

```powershell
$adapterAddress = [System.Net.IPAddress]::Parse('192.0.2.20') # Replace with the PC's adapter IPv4.
$group = [System.Net.IPAddress]::Parse('239.255.255.253')
$membership = [System.Net.Sockets.UdpClient]::new(0)
try {
    $membership.JoinMulticastGroup($group, $adapterAddress)
    Read-Host 'Multicast joined. Press Enter after the capture stops'
} finally {
    $membership.Dispose()
}
```

## Handoff to Astra on the PC

Open this repository on Windows and give Astra this prompt:

> Follow `docs/WINDOWS-WIFI-START-CAPTURE.md` for the Epson FF-680W. Identify the adapter and
> scanner IPv4, keep the existing pairing, and run one bounded Wi-Fi capture. Tell me when to
> press Start. Afterward, report whether you saw scanner IGMP, UDP `02 06` multicast, UDP
> `02 07` replies, and a TCP 2968 SYN or job request. Include relative times, packet counts and
> any capture-host visibility limits. Keep the pcapng and raw output under
> `%LOCALAPPDATA%\PhastPhoto\WiFiStartCapture`. Do not change pairing, scanner settings or firewall
> rules, and do not upload or commit the capture. Ask before any action that would reconfigure
> the scanner or install software.

In a report fit for the public repo, label addresses **scanner**, **PC**, and **paired host**, and record
only firmware, transport, lights, timing, direction, ports and message types. Omit host names, actual
addresses, MACs, serial numbers, pairing names and raw payloads. A capture can contain device identifiers
even when no pages feed. Keep personal originals out of test scans.

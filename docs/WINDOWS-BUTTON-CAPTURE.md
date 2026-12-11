# Capturing the scanner's buttons on Windows (USBPcap and Wireshark)

The plan for the open item in [PLAN.md](PLAN.md) 13.1: find out how a press of the FF-680W's front buttons reaches
the computer, by recording what Epson's own software does on Windows, and then correct `ScanButtonEvent` and
`USBTransport.scanButtonEvents()` to match.

**Result (11 Dec 2026):** runs 0, 3, 5 and 6 were done over USB, and the answer is outcome C in section 9: Start
sends `01 01 00 00 00 00 00 00` on `0x83` with nothing sent first. The findings are in [PROTOCOL.md](PROTOCOL.md)
(USB, "What Epson's software does on Windows") and [PLAN.md](PLAN.md) 13.1. Still open: Stop during a scan
(run 5 with a taller stack) and Wi-Fi (run 8). Two practical notes from that day: the scanner's root hub can
change after a restart of Windows, and the USBPcap UAC prompt must be accepted within about 30 s or tshark gives
up, so start captures from an administrator terminal.

It is written so that a person, or a Claude Code session on the Windows PC with a person at the scanner, can follow
it step by step. Nothing here needs Swift or a build: on Windows, only this file applies. Expect about two hours,
most of it installing software.

## 1. Why this is needed

What we know:

- **USB layout** ([PROTOCOL.md](PROTOCOL.md), USB): interface 0, bulk OUT `0x01` (commands), bulk IN `0x82`
  (replies), interrupt IN `0x83` (most likely the buttons). VID `0x04B8`, PID `0x016B`.
- **A public report** (welbow/epsonscan2-docker, in PLAN.md "Verified in sources only") says the buttons send 8-byte
  packets on `0x83`: `01 01 00 00 00 00 00 00` for Start, `02 00 …` for Stop, and that the first press after sleep
  only wakes the scanner. `ScanButtonEvent` is built on this.
- **Three runs on a Mac** (11 Dec 2026, macOS 27, firmware 18.60) kept a read waiting on `0x83` and saw **no packet**
  for any press: with the scanner idle, inside a session (after `1C 58` and `INFO`), and with `STAT` polled every
  100 ms beside it. `STAT` stayed `#ERR ADF PE` (feeder empty) and never carried `#PB ` (button).
- **Epson's software does get the press.** The User's Guide says the Start button opens Epson FastFoto when Epson
  Scan 2, Epson Event Manager and Epson FastFoto are installed, over USB or Wi-Fi.

So Epson's software does something that phastphoto does not: it switches the button reports on, or it asks for
them in a way we have not found, or they come by another route. The captures must answer:

| # | Question |
|---|---|
| Q1 | What do the scanner's descriptors say: configurations, interfaces, alternate settings, and for each endpoint its type, `wMaxPacketSize` and `bInterval`? |
| Q2 | Which program keeps a read waiting on `0x83`: nothing, Windows' still-image service (WIA), Epson Event Manager, or FastFoto? |
| Q3 | What does the host send before that read starts or before reports arrive: a class or vendor control request, a `SELECT_INTERFACE`, or an ESC/I-2 command on `0x01`? |
| Q4 | What arrives on `0x83` for each button: bytes, length, one packet or one for press and one for release? Does the first press after sleep only wake the scanner? |
| Q5 | If nothing arrives on `0x83`: what bulk traffic does Event Manager send, how often, and which reply changes after a press? |
| Q6 | What does the software send after it learns of a Start press, up to the start of the scan (`TRDT`)? |
| Q7 | Over Wi-Fi: after a press, does the scanner open a connection or send a datagram to the PC, or does the PC poll it? On which port? |

## 2. Privacy rules for the captures

These follow the ground rules in [CLAUDE.md](../CLAUDE.md). The repository is public.

- A USB capture holds the scanner's **serial number** (in its USB string descriptor and in `#S/N` in every `INFO`
  reply). A network capture also holds IP addresses, MAC addresses and the PC's name (Epson's software gives the
  scanner its host name). A capture of a scan holds the **image**.
- USBPcap records **every device on the same root hub**, including a USB keyboard. Do not type a password while a
  capture runs. If the keyboard shares the scanner's root hub (step 4.1 shows this), move the scanner to another
  port.
- Keep every capture, export and note in **`captures/`** at the top of the repository. It is git-ignored, as are
  `*.pcap` and `*.pcapng` anywhere. Never commit them, attach them to an issue or pull request, or upload them.
- **Do not scan photos.** Where a run scans, use blank white card or plain paper with nothing written on it.
- What goes into the repository afterwards is text only: button packet bytes, command and token names, the order of
  events, with the serial number removed and addresses replaced by `192.0.2.x`.

## 3. Set up (once)

### 3.1 What you need

- A Windows 10 or 11 PC and an administrator account.
- Wireshark, current release, from wireshark.org. In the installer, tick **Install USBPcap** (it is not ticked by
  default) and keep **Npcap** (needed for the Wi-Fi part). **Restart Windows** after installing: the USBPcap
  interfaces do not appear until then.
- Epson's software for the FF-680W, from Epson's support site: **Epson Scan 2** (with Epson Scan 2 Utility),
  **Epson Event Manager** and **Epson FastFoto**. The button needs all three.
- Git, to clone this repository.
- The scanner, its USB cable, and 3–5 sheets of blank white card about 4 × 6 in.
- **The Mac leaves the scanner alone**: no `phastphoto` command running over USB or Wi-Fi during the captures (a
  Wi-Fi session takes the scanner's lock).

### 3.2 Steps

1. Install Wireshark with USBPcap and restart. Install Epson's software.
2. Connect the scanner's USB cable **directly** to the PC (not through a hub or dock) and switch the scanner on. Let
   Windows finish installing the driver.
3. In FastFoto: **Settings → Scanner Settings → Scanner → Change**, and choose the scanner on **USB**. Under
   **Select Application**, choose **Epson FastFoto**. (The manual says USB takes priority over Wi-Fi.)
4. **Check that the button works before capturing anything.** Close FastFoto, then press **Start** on the scanner:
   FastFoto should open (an empty-feeder message is fine). If it does not, follow the manual's "Pressing the
   Scanner Button Does Not Start Epson FastFoto" first. If Epson's software does not see the press, there is
   nothing to capture.
5. Clone the repository and make the captures folder:

   ```powershell
   git clone https://github.com/ryanhunt/phastphotoswift.git
   cd phastphotoswift
   mkdir captures
   git check-ignore -v captures/run0.pcapng    # must print a .gitignore line: the folder is ignored
   ```

6. Start `captures\notes.md` with the versions: Windows (`winver`), Wireshark (Help → About), USBPcap (Settings →
   Apps), Epson Scan 2, Epson Event Manager, Epson FastFoto, and the scanner's firmware (Epson Scan 2 Utility, or
   `swift run phastphoto info` on the Mac before you start).
7. Record which Epson programs and services run, and the scanner's driver (in an administrator PowerShell, from
   the repository folder):

   ```powershell
   Get-Process | Where-Object { $_.Path -like '*Epson*' } | Select-Object Name, Path
   Get-Service | Where-Object { $_.Name -like '*Epson*' -or $_.DisplayName -like '*Epson*' } |
       Select-Object Name, DisplayName, Status
   Get-Service stisvc        # Windows Image Acquisition (WIA)
   Get-PnpDevice -PresentOnly | Where-Object InstanceId -like 'USB\VID_04B8&PID_016B*' | ForEach-Object {
       $_ | Select-Object Class, FriendlyName, Status
       Get-PnpDeviceProperty -InstanceId $_.InstanceId -KeyName DEVPKEY_Device_Service, DEVPKEY_Device_DriverInfPath |
           Select-Object KeyName, Data
   }
   ```

   Copy the results into `captures\notes.md`. The device's `InstanceId` ends in the serial number: leave it out.
   More than one device line (`&MI_00`, `&MI_01`) means the scanner has more than one interface, which matters
   for Q1.

## 4. How to capture

### 4.1 Find the scanner's root hub and address

USBPcap gives one capture interface per USB root hub: `USBPcap1`, `USBPcap2`, and so on. You need the scanner's
root hub (its **bus**, `B`) and its **device address** (`D`). The address changes every time the scanner is
switched off and on or plugged in again, so look it up again in every capture file (see 4.3).

**In Wireshark:** the start page lists `USBPcap1`, `USBPcap2` …. Click the gear icon next to each: it shows the
devices on that root hub. The one with the Epson scanner is the bus to capture. Note which other devices share
it.

**With tshark** (run 0 below does this): capture on every USBPcap interface while the scanner is switched on, then
read the bus and address from its device descriptor.

### 4.2 Start and stop a capture

Keep USBPcap's defaults: **capture from all devices connected**, **capture from newly connected devices** and
**inject already connected devices' descriptors**. The last one puts the scanner's descriptors at the start of
every capture, so every file can be read on its own.

**By hand, in Wireshark:** double-click the scanner's `USBPcapB` interface to start; the red square stops. Then
**File → Save As**, format **pcapng**, into `captures\` with the run's name.

**By an agent, with tshark:**

```powershell
$ts = 'C:\Program Files\Wireshark\tshark.exe'
& $ts -D                                     # USBPcap root hubs are listed as \\.\USBPcap1, \\.\USBPcap2, …
& $ts -i '\\.\USBPcap2' -a duration:180 -w captures\run3-event-manager.pcapng
```

`-a duration:N` stops by itself after N seconds, so an agent does not have to interrupt it. Give `-i` more than
once to capture several root hubs into one file.

- USBPcap needs **administrator rights**. When it has none it asks with a UAC prompt, which an agent's shell
  cannot answer: start the terminal (and Claude Code) with **Run as administrator**.
- No `USBPcap` interfaces listed: restart Windows after installing; run as administrator. On a USB 3 port, run
  `& 'C:\Program Files\USBPcap\USBPcapCMD.exe' -I` once (its help says USB 3.0 capture needs it) and restart.

### 4.3 The press log

Match presses to packets by time. The person at the scanner keeps this running in their own PowerShell window
during a run: **press the button, then type what you pressed and Enter** (within a second or two).

```powershell
$log = 'captures\run3-presses.tsv'          # one file per run
"epoch`tlocal`tnote" | Set-Content $log
while (($n = Read-Host 'pressed (q to stop)') -ne 'q') {
    $t = [DateTimeOffset]::Now
    "{0:F3}`t{1:HH:mm:ss.fff}`t{2}" -f ($t.ToUnixTimeMilliseconds() / 1000), $t, $n | Add-Content $log
}
```

The `epoch` column is on the same clock as `frame.time_epoch` in the exports.

### 4.4 Export a run to text

After each run, export the scanner's transfers to a tab-separated file (one line per USB request or completion):

```powershell
$ts = 'C:\Program Files\Wireshark\tshark.exe'

# The scanner's bus and address in this file (they are in the injected descriptors at the start).
& $ts -r captures\run3-event-manager.pcapng -Y 'usb.idVendor == 0x04b8' -T fields `
    -e usb.bus_id -e usb.device_address -e usb.idProduct

function Export-Scanner([string]$run, [int]$bus, [int]$address) {
    $filter = "usb.bus_id == $bus && usb.device_address == $address"
    & $ts -r "captures\$run.pcapng" -Y $filter -T fields -E header=y -E separator=/t -E occurrence=f `
        -e frame.number -e frame.time_epoch -e usb.irp_id -e usb.irp_info.direction -e usb.function `
        -e usb.usbd_status -e usb.endpoint_address -e usb.transfer_type -e usb.data_len `
        -e usb.bmRequestType -e usb.setup.bRequest -e usb.setup.wValue -e usb.setup.wIndex -e usb.setup.wLength `
        -e usb.capdata | Set-Content -Encoding utf8 "captures\$run.tsv"
}
Export-Scanner run3-event-manager 2 5       # bus and address from the line above
```

Reading the columns:

- `usb.irp_info.direction`: `0` is a request on its way to the device (FDO → PDO), `1` its completion (PDO → FDO).
  A request and its completion share `usb.irp_id`. An IN transfer's data is in its completion; an OUT transfer's
  in its request.
- `usb.transfer_type`: `0` isochronous, `1` interrupt, `2` control, `3` bulk.
- `usb.function`: the Windows URB function, e.g. `0x0009` bulk or interrupt transfer, `0x0000` select
  configuration, `0x0001` select interface, `0x0002` abort pipe.
- `usb.usbd_status`: `0xc0010000` is a cancelled request (a waiting read that was given up).
- `usb.capdata`: the payload bytes in hex (Wireshark calls it "Leftover Capture Data"). ESC/I-2 commands and
  replies are mostly ASCII, e.g. `494e464f…` is `INFO`.

If tshark rejects a field name (versions differ), find the field in Wireshark's packet details, right-click it,
**Copy → Field Name**, and use that.

### 4.5 Display filters for looking by hand

Start every filter with the scanner's bus and address: `usb.bus_id == B && usb.device_address == D && …`

| To see | Add |
|---|---|
| The button endpoint | `usb.endpoint_address == 0x83` |
| Reads requested on it (match each to a completion by `usb.irp_id`) | `usb.endpoint_address == 0x83 && usb.irp_info.direction == 0` |
| Class or vendor control requests (not standard ones) | `usb.transfer_type == 2 && usb.bmRequestType.type != 0` |
| Configuration or interface selection | `usb.function == 0x0000 \|\| usb.function == 0x0001` |
| Commands sent | `usb.endpoint_address == 0x01 && usb.data_len > 0` |
| Replies | `usb.endpoint_address == 0x82 && usb.data_len > 0` |
| The mode switches FS X / FS Y / FS Z | `usb.capdata[0:2] == 1c:58` (or `1c:59`, `1c:5a`) |
| A word in a command or reply | `usb.capdata contains "STAT"`, `usb.capdata contains "#PB "` |
| Cancelled requests | `usb.usbd_status == 0xc0010000` |

**View → Time Display Format → Time of Day** shows the same local time as the press log.

## 5. The buttons and the press script

The seven buttons, as the User's Guide names them (pages 12–13):

| | Button | In the press script | Take care |
|---|---|---|---|
| A | Power | not in the script; run 7 only | Switches the scanner off; it leaves the USB bus |
| B | Wi-Fi connect | a short press | Held more than 3 s it starts WPS; Stop cancels that |
| C | Wi-Fi on/off | a short press | Held more than 3 s it turns the wireless signal off (run 7 only); press again to turn it on |
| D | Double feed detection skip | twice: on, then off | Its light shows it is on |
| E | Slow mode | twice: on, then off | Its light shows it is on |
| F | Stop | a short press | Cancels a scan or WPS |
| G | Start | a short press, **always last** | Opens FastFoto through Event Manager, and starts a scan if prints are loaded |

**Never** switch the scanner on while holding a button (that restores the default network settings), and never
hold two buttons together (that starts WPS PIN setup).

**The press script.** About half a second per press, about 10 seconds between presses, each logged (4.3):

1. E Slow mode (on)
2. E Slow mode (off)
3. D Double feed detection skip (on)
4. D Double feed detection skip (off)
5. F Stop
6. B Wi-Fi connect (short)
7. C Wi-Fi on/off (short)
8. G Start

## 6. The runs

Name each capture `captures\runN-<what>.pcapng`, with `runN-presses.tsv` beside it, and write in
`captures\notes.md` what you saw on the scanner and the screen (lights, FastFoto opening, messages).

### Run 0: descriptors and where the scanner is (Q1)

1. Switch the scanner **off**.
2. Capture on **every** USBPcap interface for 60 s (`-i` once per interface listed by `tshark -D`).
3. Switch the scanner on within the first 10 seconds and leave it.
4. Read the bus and address (4.4), then save the configuration descriptor in full:

   ```powershell
   $f = 'usb.bus_id == 2 && usb.device_address == 5'     # yours
   & $ts -r captures\run0-enumerate.pcapng -Y "$f && usb.bDescriptorType == 0x02 && usb.irp_info.direction == 1" -V |
       Set-Content -Encoding utf8 captures\run0-config.txt
   & $ts -r captures\run0-enumerate.pcapng -Y "$f && usb.bEndpointAddress" -T fields `
       -e usb.bInterfaceNumber -e usb.bAlternateSetting -e usb.bEndpointAddress -e usb.bmAttributes `
       -e usb.wMaxPacketSize -e usb.bInterval
   ```

5. Write down for Q1: `bNumConfigurations`; `bNumInterfaces`; each interface's number, alternate settings, class,
   subclass and protocol; each endpoint's address, type, `wMaxPacketSize` and `bInterval`. Also note what Windows
   did after enumeration: `SELECT_CONFIGURATION`, `SELECT_INTERFACE`, and the first request on `0x83` (how many
   seconds after the scanner appeared, and with which program running).

From here on, capture only the scanner's root hub.

### Run 1: nothing of Epson's running (baseline, Q2)

1. Close FastFoto. Quit Epson Event Manager (its icon in the notification area, or Task Manager). Stop the Epson
   services found in 3.2 step 7, and WIA, in an administrator PowerShell:

   ```powershell
   Stop-Service stisvc -Force
   ```

2. Capture 120 s: 30 s idle, then the press script.
3. Expected: no read waiting on `0x83`, so nothing from the buttons (a USB device can only answer a read the host
   has asked for). If reads on `0x83` do appear, note which requests come first: a Windows driver, not Epson's
   programs, is asking.

### Run 2: WIA running, Event Manager not (Q2, Q3)

On Windows, scanner buttons usually reach programs through the still-image service (WIA), so this run separates
Windows' part from Epson's.

1. `Start-Service stisvc`. Leave Event Manager and FastFoto closed. Wait 30 s.
2. Capture 150 s: 30 s idle, then the press script.
3. Note whether a read on `0x83` is waiting, what was sent before it, and whether any press completes it.

### Run 3: the normal set-up, FastFoto closed (the main run: Q2–Q5)

1. Start Epson Event Manager (Start menu, or sign out and in). Restart any Epson service stopped in run 1. Leave
   FastFoto closed. Wait 30 s.
2. Capture 180 s: 30 s idle (does Event Manager poll? how often? with what?), then the press script. When Start
   opens FastFoto, leave it 20 s, then close it.
3. **Run 3b**: the same again, but hold each button about **2 s** (never 3), to tell a press packet from a release
   packet.

### Run 4: FastFoto open and idle (Q5)

1. Open FastFoto and wait until it shows the scanner as ready.
2. Capture 150 s: 30 s idle (does FastFoto poll `STAT`?), then the press script. With the feeder empty, Start gives
   a message; close it.

### Run 5: a scan started by the button, then Stop (Q6)

1. Event Manager running, FastFoto closed. Load 3 blank cards.
2. Capture 180 s. Press **Start**. When the first card has gone through, press **Stop**. Log both. When FastFoto
   shows what it scanned, close it **without saving**.
3. Note every command from the press to `TRDT`, and anything in it that names the button.

### Run 6: waking from sleep (Q4)

1. Set the sleep timer short (FastFoto **Settings → Scanner Settings → Device Settings**, or Epson Scan 2 Utility).
   Write down the old value and put it back at the end.
2. Wait until the scanner sleeps (the manual describes its power light when asleep).
3. Capture on **every** root hub for 120 s (the scanner may leave the bus while asleep; PLAN.md 10.5 saw that
   once). Press **Start** once, wait 15 s, press **Start** again.
4. Note whether the scanner stayed on the bus, and what the first and second presses sent.

### Run 7: the held Wi-Fi button and Power (optional)

1. Capture on every root hub for 150 s.
2. Hold **C** more than 3 s (wireless off), wait 10 s, press **C** again (wireless on), wait 20 s.
3. Press **A** (off), wait 10 s, press **A** (on), wait 30 s.

### Run 8: over Wi-Fi (Q7)

1. Unplug the USB cable. In FastFoto, **Settings → Scanner Settings → Change**, and choose the scanner on the
   network. Find its IPv4 address (Epson Scan 2 Utility, the router, or `arp -a` once FastFoto has connected).
2. Check that Start opens FastFoto over Wi-Fi, as in 3.2 step 4. Close FastFoto.
3. Capture on the PC's network adapter, only the scanner's traffic, for 180 s: 60 s idle, then the press script.

   ```powershell
   & $ts -D                                                          # find the Wi-Fi or Ethernet adapter
   # Put the scanner's address in place of 192.0.2.10.
   & $ts -i <number> -f 'host 192.0.2.10' -a duration:180 -w captures\run8-wifi.pcapng
   ```

4. Export a summary:

   ```powershell
   & $ts -r captures\run8-wifi.pcapng -q -z conv,tcp -z conv,udp | Set-Content captures\run8-conversations.txt
   & $ts -r captures\run8-wifi.pcapng -Y 'tcp.flags.syn == 1 && tcp.flags.ack == 0' -T fields `
       -e frame.time_epoch -e ip.src -e tcp.srcport -e ip.dst -e tcp.dstport | Set-Content captures\run8-connects.tsv
   & $ts -r captures\run8-wifi.pcapng -T fields -e frame.time_epoch -e ip.src -e ip.dst -e frame.protocols `
       -e tcp.dstport -e udp.dstport -e data.data -e tcp.payload | Set-Content captures\run8-packets.tsv
   ```

5. Note who opened each connection (the scanner or the PC), on which ports, and what happened within 2 s of each
   press. Known ports: 1865 is the "IS" protocol (PROTOCOL.md), 161 is SNMP, 5353 is Bonjour.

Afterwards: put the sleep timer back, plug USB back in if you use it, and restart any service you stopped.

## 7. What to look for

Work through the exports run by run, with the press logs beside them.

1. **Q1, from run 0.** Is there more than one interface or alternate setting? Is `0x83` on interface 0? Does its
   `wMaxPacketSize` fit the Mac's 64-byte read buffer (`USBTransport.readButton()`)?
2. **Q2.** In each run, list the requests on `0x83` (`usb.irp_info.direction == 0`) and their completions. A
   request with no completion until a press is a waiting read. Which run is the first to have one?
3. **Q3.** In the first run with a waiting read, list everything sent to the scanner before it: control requests
   that are not standard (`usb.bmRequestType.type != 0`, with `bRequest`, `wValue`, `wIndex` and data), interface
   selection, and every bulk command on `0x01` (decode the hex to ASCII; the first 4 bytes are the command, then
   `x` and the parameter length).
4. **Q4.** For each line in the press log, the completion on `0x83` within 2 s: its bytes and length. Compare with
   `01 01 00 00 00 00 00 00` (Start) and `02 00 …` (Stop). Make a table of the seven buttons, press and release.
5. **Q5.** If nothing arrives on `0x83`: the commands Event Manager repeats while idle, how often, and the first
   reply that differs after a press, token by token (`#PB `, or something new).
6. **Q6, from run 5.** The commands between the Start press and `TRDT`, and their reply tokens.
7. **Q7, from run 8.** Who opened each connection, on which ports, and what was sent within 2 s of each press.

Write the answers in `captures\notes.md`, quoting bytes, not whole replies (an `INFO` reply has the serial number).

## 8. Bringing the results back

- **The findings**, as redacted text, can be committed from Windows: on a branch, add them to
  [PROTOCOL.md](PROTOCOL.md) (USB section, and remove the button from "Not covered yet" if it is solved) and to
  [PLAN.md](PLAN.md) 13.1, with the date, Windows version, firmware and Epson software versions. Before committing,
  search the change for the serial number and for real addresses:

  ```powershell
  git diff | Select-String -Pattern '<the serial number>', 'VID_04B8&PID_016B\\', '192\.168\.', '\b10\.\d+\.\d+\.\d+'
  ```

  Push the branch and open a pull request; merge it on the Mac's side as usual.
- **The capture files** never go through git. If the Mac needs them, copy `captures\` to the Mac's `captures/`
  (also git-ignored) by USB stick or a private share, and delete them when the work is done.

## 9. Turning the answer into code (on the Mac)

Which change depends on what the captures show:

| Outcome | What it means | Change |
|---|---|---|
| **A. Switched on first** | A control request or an ESC/I-2 command comes before reports arrive on `0x83` | Send the same before the first read in `USBTransport.scanButtonEvents()` (a control request through IOUSBHost on macOS; an ESC/I-2 command through `ScannerSession`, where session logic lives). Correct `ScanButtonEvent` to the real bytes. Teach `SimulatedScanner` the rule. Test with fake pipes that it is sent first. Add the request to the iPadOS driver (`PhastPhotoUSBProtocol.h`, `Drivers/PhastPhotoUSBDriver`) |
| **B. Polled** | Event Manager repeats a command and the reply changes after a press | A parser in `PhastPhotoProtocol` (a `STAT` token in `ScannerStatus`, or a new type), a poll in `ScannerSession`, a rule in `SimulatedScanner`. If the same command works over Wi-Fi, one route serves both |
| **C. Nothing special** | A read waits from enumeration on and a press completes it, with nothing sent first | The Mac's read is the problem: compare the interface, alternate setting, `wMaxPacketSize` and the read size with Windows, and retry `phastphoto --usb button` |
| **D. Not on USB** | Event Manager reacts, but nothing changes on USB | The press went over the network although USB was plugged in: repeat run 3 with the wireless signal off (hold C), then follow run 8's result |
| **Wi-Fi** | Run 8 | If the scanner opens a connection or sends a datagram on a press, the library needs a listener; if the PC polls, a poll in `ScannerSession` over the network transport |

Then, on the Mac:

1. Make the change with a test first, and break the code once to see the test fail (CLAUDE.md conventions).
2. Run `swift run phastphoto --usb button` (with `--session` if outcome B) and press each button: the packets
   must match the capture.
3. Update [PROTOCOL.md](PROTOCOL.md) (USB, "Not covered yet"), [DEVELOPER-GUIDE.md](DEVELOPER-GUIDE.md) ("The Scan
   button over USB": drop "not confirmed on hardware" once the Mac run matches), [PLAN.md](PLAN.md) 13.1,
   [ROADMAP.md](ROADMAP.md) (the "Scan button over USB" row), the doc comment on `ScanButtonEvent`, and the
   scanner facts in CLAUDE.md if the answer cost time to find.
4. Then the rest of 13.1: `ScannerWatch` starting a scan on Start.

## 10. For an agent driving this on Windows

- The **person** installs software, answers UAC prompts, presses buttons, loads cards, keeps the press log, and
  reports lights and messages. The **agent** runs the PowerShell queries, starts and stops captures with tshark
  (`-a duration:`), exports, and writes `captures\notes.md`.
- Before each run, tell the person the run's steps and the press script, start the capture, and say when it is
  recording. Wait until it has stopped before exporting.
- Never commit, attach or upload anything in `captures\`. Ask before pushing a branch.
- The Swift commands in CLAUDE.md need the Mac. On Windows, only this file applies.

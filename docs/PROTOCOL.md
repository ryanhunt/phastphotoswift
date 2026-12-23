> Copied from [ffscan](https://github.com/eg7eg7/ffscan/blob/a041a3fe018ef1d40f6bec3f0a4209da132d0b7e/docs/PROTOCOL.md)
> (MIT, © 2026 ffscan contributors) at commit `a041a3f`. "ffscan" below refers to the Python original;
> this package follows the same protocol. It has been tested on the FF-680W only; it also accepts selected ESC/I-2
> feeders, untested (see [Other ESC/I-2 models](#other-esci-2-models-local-note-untested)). Keep local
> additions in clearly marked notes so upstream changes can be merged.

# FF-680W network protocol

How ffscan talks to an **Epson FastFoto FF-680W** over Wi-Fi. Everything here was established by
interoperability analysis of Epson's own macOS software (Epson Scan 2), then confirmed against a real scanner.
It should also apply, with small differences, to other Epson scanners that use ESC/I-2, such as the
FastFoto FF-640 and the DS series.

> Local note: SANE's epsonds backend, which lists the ESC/I-2 models it drives, does not list the FF-640.

> Addresses below use the documentation range `192.0.2.0/24`; serial numbers are replaced with `X0AB000000`.

## Overview

```
TCP 1865 ─ "IS" packets (Epson network framing)
             └─ type 0x2000 payloads carry ESC/I-2 commands and replies
                  INFO / CAPA / STAT   →  what the scanner is and what it can do
                  PARA → TRDT → IMG…   →  a scan: settings, start, pull image blocks
                  FIN                  →  leave ESC/I-2 mode
```

| Item | Value |
|---|---|
| Discovery | Bonjour `_scanner._tcp`, instance "EPSON FF-680W", port 1865 (TXT: `mdl=FF-680W`, `scannerAvailable=1`, `adminurl`) |
| Other ports | 80/443: built-in web admin. 631 and 9100 are closed. |
| USB | VID `0x04B8`, PID `0x016B` (USB 3); Epson's internal model ID `ES0170`. See [USB](#usb). |
| Command set | ESC/I-2 (Epson Scan 2 `ESCommandType` 4, class `ESCI2Scanner`) |
| Image format | JPEG only (no raw RGB over the wire) |

## 1. "IS" packets (network framing)

Every packet starts with a 12-byte header, big-endian:

```
offset  0  'I' 'S'
        2  type (u16)            requests 0x2xxx; replies set the high bit (0x2000 → 0xA000)
        4  0x00 0x0C             (the scanner sends 0x38 0x0C here)
        6  payload length (u32)
       10  0x00 0x00
       12  payload
```

| Type | Direction | Meaning |
|---|---|---|
| `0x8000` | ← | Hello, sent by the scanner as soon as you connect. Payload `01 04 00 00 00`; while another client holds the scanner it also carries that client's IPv4 address. |
| `0x2100` | → | Lock (claim the scanner). Payload `01 A0 04 00 00 01 2C`. Reply `0xA100` with `06` (ACK). |
| `0x2101` | → | Unlock. Reply `0xA101`, empty. |
| `0x2000` | → | ESC/I data. Payload = `data_len (u32)` + `reply_len (u32)` + data. Reply `0xA000`. |

> Local note: checked on an FF-680W (firmware 18.60) on 23 Dec 2026, held by Epson Scan 2 and by a second client of ours.
> The hello is 12 bytes and names the holder, then the scanner closes the connection without answering a lock. Its holder
> isn't disturbed. A scanner that hangs up on the lock is reported as busy whatever its hello said, and one that doesn't
> answer as timed out. A NAK (`15`) in the lock reply is read as a refusal too: a guess from the USB side, not seen on a
> scanner.

**The scanner never sends more than `reply_len` bytes.** To read a reply body you send another `0x2000`
packet with no data and `reply_len` = the number of bytes still wanted. A command sent with `reply_len` larger
than the 64-byte header (to get header and body in one go) is never answered, and the scanner then stays locked
to that client until it is switched off and on: every block costs two round trips.

After locking, send `1C 58` (FS X) with `reply_len` 1: the scanner answers `06` and switches to ESC/I-2.

## 2. ESC/I-2 commands

A request is a 12-character ASCII header, optionally followed by a parameter block, sent in **one** `0x2000` packet:

```
<4-char command> 'x' <7 hex digits: parameter block length> [parameter block]
e.g.  INFOx0000000        PARAx0000062#ADFDPLX...
```

The reply is a 64-byte header of the same shape: `<command>x<7 hex digits: body length>` followed by tokens,
padded with `#---`. Then read the body (see "never more than reply_len" above).

### Tokens

Parameters and replies are a sequence of `#KEY` (3 characters after `#`) followed by typed values:

| Prefix | Example | Meaning |
|---|---|---|
| `d` + 3 digits | `d600` | small decimal |
| `i` + 7 digits | `i0002550`, `i-000020` | integer (may be negative) |
| `x` + 7 hex digits | `x0010000` | hex number |
| `h` + 3 hex digits + bytes | `h007FF-680W` | string of that many bytes, padded to a multiple of 4 |
| anything else | `FEED`, `JPG ` | a 4-character word (space-padded) |

One key can repeat: `#ADFTYPEFEED#ADFDPLX1SCN` is two `ADF` entries.

### Commands used by ffscan

| Command | Purpose |
|---|---|
| `INFO` | Model, firmware, serial, feeder geometry |
| `CAPA` | Capabilities (`CAPB` = back-side capabilities, empty on this model) |
| `STAT` | Status: no `#ERR` = ready; `#ERRADF PE  ` feeder empty; `#ERRADF PJ  ` jam |
| `PARA` | Scan settings (reply `#parOK  ` or a list of rejected tokens) |
| `TRDT` | Start the scan (the scanner starts feeding) |
| `IMG ` | Pull image data (poll) |
| *(in `PARA`)* `#BSZ` | Image block size. **Send it.** Without it the scanner uses 64 KB blocks; each block costs two round trips, which caps Wi-Fi throughput (~0.7 MB/s measured). Epson's engine sends `BufferSizeValue` from its model file, default `0x100000` (1 MiB). The scanner answers `#parOK` to any value. |
| `CAN ` | Cancel a running scan |
| `FIN ` | Leave ESC/I-2 mode |

A command that isn't valid in the current state is answered with `INVDx0000000`.

### What the FF-680W reports

`INFO` (abridged):
```
ADF   TYPE FEED · DPLX 1SCN (one-pass duplex) · ALGN CNTR (centred) · AREA d850 i0001550
      AMIN d200 d200 · AMAX d850 i0024000 · RESO d600
PRD "FF-680W" · VER "ADF 18P4" · PRV "18.61.SP18P4" · S/N "X0AB000000" · DSZ 1536
```
Lengths are in 1/100 inch: 2″ minimum, 8.5″ wide, up to 240″ long; 600 dpi optical.

`CAPA` (abridged):
```
ADF   DPLX PEDT (paper-end detection) DFL1 DFL3 (double-feed levels) LDF CRP SKEW OVSN
COL   C024 (24-bit colour) M008 (8-bit grey) R008 G008 B008
FMT   JPG       JPG RANG d001..d100 (quality)
GMM   UG10 UG18 (gamma 1.0 / 1.8)    GMT  RED GRN BLU MONO (custom tables)
RSM / RSS   50 75 100 150 200 240 300 360 400 600 (main / sub-scan dpi)
CRP RANG -20..20 · LAM ON OFF (laminated photo mode)
```

## 3. A complete scan

```
→ STAT                                            ← (no #ERR: photos loaded)
→ PARA #ADFDPLXPEDTSKEWDFL1#COLC024#FMTJPG #JPGd090#GMMUG18
       #RSMi0000300#RSSi0000300#ACQi0000000i0000000i0002550i0010800#BSZi1048576
                                                  ← PARAx0000000#parOK
→ TRDT                                            ← TRDTx0000000
→ IMG   (repeat every ~0.2 s)
    ← IMG x0000000                                  nothing yet: the photo is still feeding
    ← IMG x0000265 #psti0002550d000i0010800 #typIMGA   page start, side A; JPEG data begins (FFD8)
    ← IMG x0100000 #typIMGA                          more JPEG data (blocks up to #BSZ; 64 KB without it)
    ← IMG x0000000 #peni0002550i0001263 #typIMGA     page end: real size 2550 × 1263
    ← … the same for #typIMGB (side B) …
    ← IMG x0000000 #peni…#lftd000#typIMGB            last page: 0 left in the feeder
→ IMG                                             ← INVDx0000000   (transfer finished)
→ FIN
```

`#ADF` takes several 4-character flags concatenated: `DPLX` duplex, `PEDT` stop at the end of the paper,
`SKEW` straighten, `DFL1`/`DFL3` double-feed detection. `#ACQ` is x, y, width, height in pixels: always the
full 8.5″ width, with the height as the longest photo you expect.

### Things that are easy to get wrong

- **Keep polling `IMG`.** It returns empty replies while a photo feeds. Stopping early aborts the page,
  the photo still ejects, and the scanner then reports a jam (`PJ`).
- **Fix the JPEG height.** The JPEG's SOF header carries the *requested* `#ACQ` height. Patch it to the
  height from `#pen`, or every image gets a long blank bottom.
- **Sides.** Photos load face up, so **side B (`IMGB`) is the picture** and side A is the back of the print.
  A single-sided scan (no `DPLX`) reads only side A, the side facing down: to get just the pictures that way,
  load the prints face down.
- **No per-side settings.** `PARB` (settings for the second side) exists but answers `#parFAIL` to every
  parameter set, even one identical to `PARA`, and `CAPB` is empty: both sides of a duplex scan always share
  resolution, colour and quality.
- **Hardware crop** (`CRP `) depends on firmware and requested scan length. Upstream ffscan reported no
  visible effect. On the FF-680W with firmware 18.60.SP14P2 (27 Nov 2026), `PEDT` alone is ignored, so
  every page runs to the full `#ACQ` height (`#pen` echoes it back) and a stack stops after the first print.
  `#ADF…CRP PEDT…` makes the scanner stop at the paper's end and cut each side to the paper, in both directions:
  an A4 print came back 2490 × 3524 at 300 dpi, and two 80 mm receipts 938 px wide, one per page. SANE's epsonds
  backend found the same on the FF-680W (sane-backends MR 919). ffscan's own code gave 2550 × 10800 on this
  scanner. With `CRP ` there is no backing left around the print to crop in software.
  *29 Nov 2026:* at 600 dpi with a 36-inch request the scanner stopped at the paper's end but returned the
  full 8.5-inch width with backing on both sides. [Shortening the request](#hardware-crop-at-600-dpi)
  restored hardware width cropping. Keep checking the returned width (`ScanSettings.isCut(width:)`).
- **The feeder takes the bottom sheet first**, as Epson's loading guide shows: a stack scans in the reverse of the
  order it is stacked in, top to bottom.
- **Photos added mid-scan:** a print added after `#lftd000` isn't fed; start a new `TRDT`.
- **The 300 dpi edge strip.** The outermost columns of a 300 dpi scan differ from the grey backing; sample
  the background colour slightly inward when cropping.

### Hardware crop at 600 dpi

On 19 Dec 2026, the FF-680W (18.60.SP14P2) scanned a narrow test sheet in duplex at 600 dpi.
The requested width was always 5100 pixels. The only change within each pair was the maximum
height in `#ACQ`. The measurements below are scanner results before any image processing.

| Connection and parameters | Maximum height | Side A (px) | Side B (px) |
|---|---:|---:|---:|
| Wi-Fi, document preset | 21600 (36 in) | 5100 × 2484 | 5100 × 2484 |
| Wi-Fi, document preset | 9300 (15.5 in) | 1796 × 2472 | 1796 × 2456 |
| USB, document preset | 9300 (15.5 in) | 1836 × 2456 | 1804 × 2464 |
| USB, FastFoto feeder and crop parameters | 21600 (36 in) | 5100 × 21600 | 5100 × 21600 |
| USB, FastFoto feeder and crop parameters | 9300 (15.5 in) | 2108 × 2768 | 2100 × 2752 |

The 15.5-inch request is `#ACQi0000000i0000000i0005100i0009300`. The scanner's `EXI ` reply
lists 15.5 inches as the normal-speed limit at 600 dpi and 36 inches at 300 dpi. These two
lengths were tested at 600 dpi. The exact point at which cropping changes is unmeasured.
With paper loaded, neither USB nor Wi-Fi returned a pre-feed size in `STAT` (empty body and
no `#PSZ`, the field Epson Scan 2 checks for detected document size). `RESA` gives the requested
area. The `#pen` dimensions arrive after `PARA` and `TRDT`, too late to select a different
hardware crop for that sheet. Avoid a short maximum when a stack might contain longer originals.

The document preset used `#ADFDPLXSKEWCRP PEDT`. A temporary USB test used the feeder and crop
fields from the [Windows FastFoto capture](#what-epsons-software-does-on-windows-usb-capture)
(`#ADFCRP DFL3DPLX`, `#CRPi0000020`, `#DFAi0000000i0001550`, `#LAMOFF `, `#PAGd000`).
It retained our standard gamma and JPEG settings. The photo combination left a larger area.
Multiple controls differed between the two profiles, so this comparison cannot isolate the
effect of the numeric `#CRP` adjustment alone.

In the installed Mac FastFoto 2.1.17, `ScanAndEdit._scan` caps the scanner resolution at 600 dpi
and sets double-feed detection and long-paper mode by photo type. `DCScanController.applySettings`
selects automatic or long document size, requests duplex, colour and paper deskew, and sets
transfer compression quality 93. Driver settings can be translated before reaching the wire.
The [Epson user guide](https://files.support.epson.com/docid/cpd5/cpd55191.pdf#page=65) distinguishes
panoramas over 15.5 inches. The [Mac document captures](https://github.com/mtheuma/epson2paperless/tree/b48c45cf3158a1f75844878be31d598ca11772e4/tools/pcap-extract/captures/ff-680w)
show `SKEW` and `DFL1` at lower resolutions. No separate photo/document flag was identified.
The 600 dpi tests used the Swift client. There is no direct 600 dpi FastFoto wire capture here.

### FF-680W profile checks

The [profiles](DEVELOPER-GUIDE.md#ff-680w-scan-profiles) use the same ESC/I-2 parameters on USB and
Wi-Fi. Separate sessions on firmware 18.60.SP14P2 accepted the generated `PARA` blocks. `RESA` confirmed
the settings for each profile, long paper at 200, 300 and 600 dpi, crop margin values −20, −1, 0, 1
and 20, and all five `COL` modes with the two `GMM` choices represented. The `CRP ` flag in `#ADF`
enables hardware crop. The optional separate `#CRP` integer adjusts its margin, for example
`#CRPi-000005` for −5. These were parameter checks without `TRDT`. The maximum paper lengths
have not been physically fed.

## USB

The same ESC/I-2 commands, as raw bytes on interface 0's bulk endpoints (OUT `0x01`, IN `0x82`; `0x83` is an
interrupt endpoint that carries the Start button, see below). There is no "IS" framing and no lock: claim the interface,
send `1C 58` and read the `06`, then commands as above, reading exactly the bytes expected (64-byte header,
then the body).

- **On macOS, match the interface with vendor, product, `bInterfaceNumber` and `bConfigurationValue` (1).** USB
  matching takes only whole key combinations: without the configuration value, `IOServiceGetMatchingService`
  finds the device but not its interface (macOS 27, 29 Nov 2026). Epson's driver did not hold interface 0.
- **A command's header and its parameter block are separate bulk transfers.** Sent as one transfer, `PARA`
  is never answered.
- **A session that dies mid-scan (its process killed) leaves the scan running**, and while it runs the scanner
  takes only scan commands (29 Nov 2026, macOS, firmware 18.60). It holds the dead session's last reply and
  accepts no write until that is read. Anything but `IMG `, `CAN ` and `FIN ` (even `1C 58`, answered `UNKN`)
  made it stop accepting writes, and so did a USB device reset mid-page (upstream's `_enter_usb`). Left unpolled
  for about half a minute, the print in flight jams; after that only switching the scanner off and on frees USB,
  while Wi-Fi keeps working. What frees it: read what it holds whole (a short read overruns, loses the reply and
  stalls the pipe), poll `IMG ` until the page ends (`#pen`) and a reply carries no `#typ`, then `CAN ` and
  `FIN `; the scan stops with no jam (the scanner ejects the sheets already in the paper path and leaves the rest
  in the feeder) and the next `1C 58` gets `06`.
- **`#nrd` (not ready) comes in the reply header**, not the body: `STATx0000000#nrdBUSY` with an empty body while
  the scanner ejected sheets after such a recovery (iPad, 29 Nov 2026). With no `#ERR` the status still isn't
  ready; `ScannerStatus` reads both. To tell a fresh scanner from one
  mid-scan without breaking that rule, send `IMG ` before `1C 58`: outside command mode it gets a one-byte NAK
  (`15`), in command mode without a scan `INVD`. `USBTransport` does this before the first bulk command
  after opening (about 0.7 s). The interrupt listener can wait for Start before this check.
- **Unplugging mid-scan** aborts the transfer (`kIOReturnAborted`, "Unable to send IO.") and resets the scanner's
  USB side: after replugging it answers `IMG ` with the NAK of a fresh scanner.
- **A cancel** (`CAN ` between `IMG ` polls) stops a stack within a page, with no jam.
- Measured at 600 dpi: each side's data arrives in ~0.3 s of transfer, against ~4.5 s over Wi-Fi. A print then
  takes ~6.5 s, the scanner's own speed, for one side or both.

### Start on macOS

Claim interface 0, configuration 1 and queue one asynchronous interrupt read on `0x83` before any bulk
commands. Size the request to the endpoint's advertised maximum packet size. On the FF-680W the Start
report fills exactly eight bytes. Earlier 64-byte reads never completed on a single press. No `STAT`
polling or setup command is needed. After the report, run the usual scan session on the same transport.

On 19 Dec 2026 (macOS 27.2.1), `phastphoto --usb scan --on-start --preset documents` received
`01 01 00 00 00 00 00 00` on two separate runs. One press scanned one sheet and a second run scanned
two sheets from one press. ImageIO decoded the six JPEGs. Both runs released the interface.

### Start on iPadOS

On 21 Dec 2026 an M1 iPad Pro with iPadOS 27.3 and development-signed driver build 24
received the FF-680W report `01 01 00 00 00 00 00 00` before any bulk command. One empty-feeder
press completed and released USB. Cancelling a second wait released USB. After rearming,
one physical Start scanned two sheets over the same attachment. ImageIO decoded A and B of
both sheets in memory. No images were saved. Unplugging while armed ended the wait with a
connection error. After reconnect the old attachment failed, then fresh enumeration and a
new press delivered the same report. Cancelling another pending read allowed a manual
duplex scan immediately afterwards. Both sides decoded and USB was released. No physical
Stop report was verified.

To repeat, launch the USB harness with `--usb-start-check`. Add `--listen-once` to arm without
feeding when exactly one FF-680W is the only attachment. Refresh after a replug. The harness
writes status lines to `Documents/start-check.txt`. Use spare sheets for the duplex checks.

Build 23 released the action after submission. The completion callback asserted in
`OSAction::GetReference()`. The original driver stayed active across an in-place update until
USB was reconnected. Build 24 retains the action and checks identity without reference storage.

### What Epson's software does on Windows (USB capture)

Recorded with USBPcap and Wireshark on 11 Dec 2026: Windows 11, firmware 18.60, Epson Scan 2 6.7.71, Epson Event
Manager 3.11.85, Epson FastFoto 2.1.20. The method is in [WINDOWS-BUTTON-CAPTURE.md](WINDOWS-BUTTON-CAPTURE.md).
The capture files are not in the repository (they hold the serial number and scanned pages).

**Descriptors.** USB 3.1, one configuration, two interfaces, each with one alternate setting:

| Interface | Class / subclass / protocol | Endpoint | Type | `wMaxPacketSize` | `bInterval` |
|---|---|---|---|---|---|
| 0 | `FF` / `FF` / `FF` | `0x01` OUT | bulk | 1024 | 0 |
| 0 | `FF` / `FF` / `FF` | `0x82` IN | bulk | 1024 | 0 |
| 0 | `FF` / `FF` / `FF` | `0x83` IN | interrupt | 8 | 11 |
| 1 | `FF` / `AA` / `01` | `0x08` OUT | bulk | 1024 | 0 |
| 1 | `FF` / `AA` / `01` | `0x89` IN | bulk | 1024 | 0 |

Windows binds interface 0 to its scanner driver (`usbscan`, device "EPSON FF-680W") and interface 1 to WinUSB
(device "EPSON Utility"). Nothing used interface 1 in any capture, not even the firmware updater.

**The Start button.**

- A press of Start completes a read on `0x83` with 8 bytes: `01 01 00 00 00 00 00 00`. Seen seven times. There
  is one packet for each press. A press held for 2 s gives the same one packet, with no packet on release.
- **Nothing is sent to the scanner first.** No class or vendor control request, no interface selection, no
  ESC/I-2 command. Windows' driver queues a read on `0x83` about 1 s after the scanner is enumerated, with no
  Epson program running, and queues the next read 1 ms after each packet.
- **The first press after sleep sends nothing.** It only wakes the scanner; the next press sends the packet.
  Tested once on purpose (71 minutes idle, all lights off, the scanner still enumerated: first press, lights on
  and no USB traffic of any kind; second press, the packet) and seen twice by accident. Presses 5.5 minutes or
  less after the last USB session or button press were always reported; a press about 8 minutes after was not.
  The sleep timer read 10 minutes (`#SAVd010` in maintenance `RESA`).
- **Only Start is reported.** With the scanner idle, Stop, slow mode, double feed detection skip and the two
  Wi-Fi buttons sent nothing on USB. Stop while a scan runs was not tested.
- The press does not appear in any ESC/I-2 reply. On Windows it travels: `usbscan` → a still-image event
  ("Start Button") → Epson Event Manager, which Windows starts if it is not running → FastFoto. FastFoto then
  opens the scanner as it does when started by hand (below); its first command came 6.4 s after the press.

**The opening sequence.** Each time FastFoto opens the scanner it sends this, up to three times in 4 s. Every
mode is left with `FIN ` before the next `1C 5x`, each answered `06`:

1. `1C 59` (inquiry): `INFO`, `EXI `, `CAPA`, `FIN `.
2. `1C 5A` (maintenance): `INFO`, `CAPA`, `PARA` with the 12-byte block `#D&Tx…` (sets the scanner's clock;
   answered `#parOK`), `RESA` with no parameter block, `FIN `.
3. Four times: `1C 59`, `STAT`, `FIN `. FastFoto's status polls always use inquiry mode, one mode entry each.
4. `1C 58` (control): `INFO` twice, `FIN `.

Replies on firmware 18.60 (the serial number left out):

- `EXI ` returns JSON: `{"NormalSpeedLength":[{"Resolution":300,"Length":3600},{"Resolution":600,"Length":1550}],
  "MaxLength":[{"Resolution":200,"Length":24000},{"Resolution":300,"Length":21500},{"Resolution":600,
  "Length":5300}]}` (lengths in 1/100 in).
- Maintenance `INFO`: `#ADF` with `RKIT i0200000`, `rkit i0198000`, `BGLF` and `BGLB` (eight numbers each),
  then `#PRD`, `#VER`, `#DSZ`, `#fup`, `#isn`, `#mem`, `#psv`.
- Maintenance `CAPA`: ranges for `#ADF` `SCNT`, `DCNT`, `CCNT`, `LMP1`, `LMP2`, `JAM `, `DFUS`, `DFLN`, `FATL`,
  `RKIT`, `SPDC`, `ORGM`, `TOPF`, `TOPB`, `MAGF`, `DENB`; `#ERRLIST`, `#SAVRANG d001 d120`,
  `#POFLIST d000 d030 d060 d120 d240 d480 d720`, `#D&TRANG`, `#GLSLIST OFF LOW NORM`.
- Maintenance `RESA`: a value for each of those `#ADF` words, then `#ERR` (the last errors, such as `PJ  ` and
  `DFED`), `#SAV`, `#POF`, `#D&T`, `#GLS`, `#PNC`, `#BSZ`.
- Inquiry `STAT`: `#ERRADF PE  ` with the feeder empty, an empty body with paper loaded.

**A scan by FastFoto** (Start pressed with three blank sheets loaded): `1C 58`, `STAT`, `PARA`, `TRDT`, then
`IMG ` about every 1.5 ms until the last reply carries `#lft d000`, then `STAT` and `FIN `. Its 996-byte
parameter block: `#ADF CRP DFL3 DPLX`, `#RSM i0000300`, `#RSS i0000300`, `#COL C024`, `#FMT JPG `, `#JPG d090`,
`#GMM UG10`, `#GMT` for `RED `, `GRN ` and `BLU ` (256 bytes each), `#CMX UM08` (9 bytes), `#CRP i0000020`,
`#DFA i0000000 i0001550`, `#LAM OFF `, `#PAG d000`, `#ACQ i0000000 i0000000 i0002550 i0010800`, `#BSZ i1048576`.
So Epson's own software sends hardware crop (`CRP `) and the 1 MiB buffer on this firmware. Each side came as
`#pst`, data blocks, `#pen`, side A before side B.

**FastFoto colour parameters.** In that 300 dpi capture, bytes 64–899 of the parameter block
(zero-based) hold the following sequence. `ScanSettings.fastFotoColor` reproduces this section
only. The other parameters retain the caller's settings.

| Offset | Field | Payload |
|---|---|---|
| 64 | `#GMMUG10` | Gamma 1.0 |
| 72 | `#GMTRED h100` | Input 15–208 maps to input + 1 |
| 340 | `#GMTGRN h100` | Input 53–142 maps to input − 1 |
| 608 | `#GMTBLU h100` | Same as green |
| 876 | `#CMXUM08h009` | Identity matrix `20 00 00 00 20 00 00 00 20` (hex), then three zero pad bytes |

Each `GMT` value contains 256 binary bytes indexed by input level. Ranges are inclusive.
All other levels map to themselves. The entire block remains one parameter write after the
command header. These values describe the scanner request, independent of any later app edits.

**The firmware updater** (Epson Firmware Updater, over USB) stays in control mode: `1C 58`, `INFO`, `STAT`, then
`fwup` with the file's length as its parameter length (`fwupx0E93000`), the file in 1536-byte writes on `0x01`,
the reply `fwupx0000000#parOK` about 1 s after the last write, and `FIN `. Six seconds later the scanner left
the bus and came back; `INFO` then carried `#nrdBUSY` in its header for 11 s. In this run the scanner kept
firmware 18.60 and the updater reported a failure after polling `INFO` and `STAT` once a second for 10 minutes.
The cause is not known. This package must never send `fwup`.

## Other ESC/I-2 models (local note, untested)

`ScannerModel.all` includes the FF-680W and selected DS, ES and RR feeders and multifunction printers from SANE's epsonds backend
(sane-backends `doc/descriptions/epsonds.desc` and `backend/epsonds.c`, master, read 11 Dec 2026).
The FF-640 is a separate untested entry. [VueScan 9.5.90](https://www.hamrick.com/newsletter/Newsletter-8.html)
lists it among ESC/I-2 scanners. [OEM Drivers](https://oemdrivers.com/image-scanner-epson-fastfoto-ff-640)
reports USB `04B8:015F`. Confirm the descriptors, expected `#PRD` of `FF-640` and control replies on hardware.
**Only the FF-680W has scanned.** An ET-2710 has answered the [read-only queries](#et-2710-queries).

- **Discovery is the same.** epsonds browses Bonjour `_scanner._tcp`, keeps instances named "EPSON…", and looks the
  TXT `mdl` up in its model list. Its network code uses the same "IS" packets on TCP 1865.
- **`#BSZ`:** epsonds asks the DS-70, DS-80W, ES-50, ES-55R, ES-60W and ES-65WR for 256 KiB blocks
  (`#BSZi0262144`), every other model for 1 MiB. `ScannerSession` lowers the block size to
  `ScannerModel.maximumBlockSize` (also 256 KiB for the ES-60WW and ES-60WB, which share the ES-60W's USB ID).
- **Upside-down second side:** epsonds turns the back side of duplex scans (side B here) 180° for the DS-1610,
  DS-1630 and DS-1660W. This package leaves the pages as they come (`ScannerModel.backSideUpsideDown`).
- **Colour:** epsonds sends a tone table to every model but the DS-1730, and a colour matrix to some families. This
  package sends neither (except `fastFotoColor`), so colours differ a little from SANE's; the FF-680W needs none.
  epsonds sends the DS-1730 no `#GMM` at all; nor does this package (`ScannerModel.hasFixedColor`).
- **Untested printers.** Bonjour advertises a series name. `INFO #PRD` can instead contain `PID ` and four
  uppercase hexadecimal USB product ID digits. For example, ET-2700 and L4150 share `PID 1135`.
- **Feeder.** Require `INFO #ADF`. Use `AMIN` and `AMAX` (fallback `AREA`) in hundredths of an inch.
  The iPad driver matches interface 0. The Mac reads endpoints from the USB descriptors.
- **Untested models.** Before `PARA`, check both `RSM` and `RSS` against `CAPA` lists or ranges, require JPEG
  and the selected colour and feeder flags, and send `PEDT` only when advertised. Omit absent `GMM` and
  `JPG` controls at their default settings. This uses control `CAPA`, separate from maintenance mode.

The following also come from epsonds and its bug reports (read 24 Dec 2026). They are in the code, tried only with the
simulator, and the FF-680W's command sequence is unchanged by them unless it sends the reply in question.

- **Resolution:** epsonds notes that `#RSMi` isn't accepted everywhere and sends `#RSMd300#RSSd300` up to 999 dpi.
  Models other than the FF-680W get the same form.
- **Second scan:** the ES-60W answers `STAT` with an empty feeder after a scan, whatever is loaded, until `FIN ` and
  a new `FS X` ([SANE issue 841](https://gitlab.com/sane-project/backends/-/issues/841)). epsonds now does this after
  every feeder scan. `ScannerSession` does it before the next command, for models other than the FF-680W. epsonds also
  sends `RESA` afterwards; this package doesn't.
- **`#atnCAN `** in an `IMG ` reply: someone cancelled on the scanner. `ScannerSession` sends `CAN ` and throws
  `cancelledOnScanner`.
- **`#nrdBUSY` to `INFO`:** epsonds asks up to four times, 2 s apart. `ScannerSession.open()` does the same when the
  reply has no `#PRD`.
- **Glass:** the parameter block starts with `#FB ` and no flags, in place of `#ADF`. `INFO #FB AREA` gives the size
  in hundredths of an inch and `CAPA #FB RSMS` the resolutions. epsonds doesn't ask `STAT` first (this package does,
  and ignores `#ERRADF`), rounds the width down to a multiple of 8 pixels, measures from the left unless `#FB ALGN`
  says otherwise, and takes the first `#pen` as the end: it sends no further `IMG `, and needs no `FIN ` before the
  next `PARA`. What a scanner answers to an `IMG ` after that isn't known. **Not tried on hardware.**
- **TLS (not in this package):** if port 1865 accepts the connection but sends no welcome within 5 s, epsonds
  reconnects to the same port with TLS. It doesn't say which models need that. Such a scanner times out here on Wi-Fi.

### ET-2710 queries

On 23 Dec 2026 `phastphoto info`, `capa` and `status` (macOS 27.3.1) worked on an ET-2710, a flatbed
multifunction printer. It was on Wi-Fi, reached by IPv4 address from another subnet, without Bonjour.
No scan was tried. The model remains untested.

- **`INFO`:** `#PRD` is `PID 1143`, padded to 16 characters with spaces (shared with the L3150), `#VER` `FB  1.08`, `#IMX` 65535 × 65535 and
  `#DSZ` 1536. `#FB ` has `ALGN` `LEFT`, `AREA` 850 × 1170 and `RESO` 1200. There is no `#ADF`.
- **`CAPA`:** `#FB ` has `RSMS` `LIST` 75, 150, 300, 600 and 1200. `#RSM` lists the same values, and `#RSS`
  adds 400 and 2400. `#COL` `C024`, `M001`, `M008`; `#FMT` `RAW `, `JPG `; `#JPG` 1–100; `#THR` 0–255;
  `#GMM` `UG10`, `UG18`; `#GMT` `RED `, `GRN `, `BLU `, `MONO`; `#CMX` `UNIT`, `UM08`.
- **`STAT`:** ready.

`INFO` and `CAPA` were the same on 24 Dec 2026. `SimulatedScanner(.et2710)` answers with them.

## USB and Wi-Fi maintenance reads

On 19 Dec 2026 the Swift package read an FF-680W running 18.60.SP14P2 over USB and Wi-Fi.
In an open control session, send `FIN `, enter maintenance with `1C 5A` (one-byte ACK), read
`INFO`, `CAPA` and `RESA` with empty parameter blocks, then send `FIN ` and return to control
with `1C 58` (one-byte ACK). Read the 64-byte header and pull the body separately as usual.
No `PARA`, clock write, counter reset or paper feed is needed. The Wi-Fi test allowed 500 ms
after each mode-ending `FIN `. USB required no delay. Ordinary `STAT` worked after both reads.

| Field | Meaning on the tested FF-680W |
|---|---|
| Control `#PRV`, `#S/N` | Device revision and serial number |
| Maintenance INFO `#ADF RKIT`, `#ADF rkit` | Roller life (200,000 sheets) and near-end warning (198,000) |
| RESA `#ADF RKIT` | Sheets on the installed roller kit |
| RESA `#ADF SCNT`, `#ADF DCNT` | Single-sided and duplex sheets. Their sum matched the lifetime ADF count. |
| RESA `#ADF JAM ` | Jam count |
| RESA `#ADF DFUS`, `#ADF DFLN` | Ultrasonic and length detection counters. DFUS matched SNMP with DFLN zero. If DFLN is missing or nonzero, retain the raw counters and leave the combined total unknown. |
| RESA `#SAV`, `#POF` | Sleep and power-off minutes. CAPA lists power-off choices. |

Both maintenance paths agreed with the SNMP sheet, jam, double-feed, roller and timer values.
The public API returned the same roller warning threshold and device revision over both transports.
The network scanner was available again after the read.

### Power timers and roller counter

On 19 Dec 2026 a temporary Swift test changed the FF-680W's timers over USB and then over Wi-Fi
on firmware 18.60.SP14P2. Both connections reported the same maintenance `CAPA` choices.

| Setting | Allowed minutes | Temporary change | Restored |
|---|---|---|---|
| Sleep (`#SAV`) | 1–120 | 11 | 10 |
| Power-off (`#POF`) | 0 (Off), 30, 60, 120, 240, 480, 720 | 30 | Off |

In maintenance mode the test sent one field per `PARA` using a three-digit decimal value.
It checked `#parOK` and read `RESA` after each write. A fresh session confirmed the changed pair.
On each transport the test then restored the original values in reverse order, checked them in a
new session and verified them independently over SNMP. Roller usage and lifetime sheet counts
were unchanged. The test checked saved values across sessions. It did not time the idle transitions
or power-cycle the scanner.

A second hardware test used the public `ScannerConnection.Route.setSleepTimer(minutes:)` and
`setPowerOffTimer(minutes:)` methods on USB and the selected Bonjour route. Both methods returned
the requested values. A new session and independent SNMP reads confirmed both the temporary
settings and the restoration shown above on each connection. The roller and lifetime counts
were unchanged.

The [package setters](DEVELOPER-GUIDE.md#power-timers-and-roller-replacement) use the same sequence
for each change under the session's wire lock. They check `CAPA` (`#SAVRANG` or `#POFLIST`) and
current `RESA` before sending a single `PARA` field such as `#SAVd011` or `#POFd030`. A second
`RESA` must confirm the requested change and preserve the other timer and counts. Health reads
and SNMP remain read-only.

**Roller reset has only been tested in simulation.** Both transports advertised a maintenance `#ADF RKIT` range
including zero. Epson's [FF-680W guide](https://files.support.epson.com/docid/cpd5/cpd55191.pdf#page=88)
documents resetting the kit count after roller replacement. The Epson Scan 2 source has a dedicated
[roller counter setting](https://github.com/mfeldheim/epsonscan2/blob/301c366f73a4bd648c07cce9c8730ee92f2bef92/src/ES2Command/Src/Command/ESCI2/ESCI2Accessor.cpp#L6873-L6880)
and a [separate reset action](https://github.com/mfeldheim/epsonscan2/blob/301c366f73a4bd648c07cce9c8730ee92f2bef92/src/Standalone/configurationdialog.cpp#L338-L346).
The [maintenance parameter encoder](https://github.com/mfeldheim/epsonscan2/blob/301c366f73a4bd648c07cce9c8730ee92f2bef92/src/ES2Command/Src/Command/ESCI2/ESCI2Command.cpp#L1283-L1295)
uses a hexadecimal counter. The separate reset method checks that the range starts at zero and
the live usage matches the caller's confirmed count. It sends only `#ADFRKITx0000000` and checks
for zero usage with unchanged lifetime counts and timers. No counter write was sent to hardware.

## SNMP (scanner health)

*phastphotoswift, 28 Nov 2026, firmware 18.60.SP14P2; not from ffscan.* The scanner answers SNMP v1 on UDP 161
with community `public`, beside the "IS" protocol: no lock, no session. Read-only walks found, in Epson's tree
(`1.3.6.1.4.1.1248`):

- **Firmware** at `…1.2.2.2.1.1.2.1.n` with labels at `…1.2.2.2.1.1.3.1.n` (`Main FW`, `Serial No.`,
  `Network FW`, `FW Package`); match rows by label.
- **The roller assembly kit** at `…1.4.2.14.1.1.<column>.1.1`: name in column 3 (spelt "Roller Assemblly Kit"),
  life in 6 (200000, Epson's published figure), count in 7.
- **Lifetime counters** at `…1.4.2.6.1.1.<column>.1.1`, the numbers on Epson Scan 2 Utility's Counter tab
  (labelled 29 Nov 2026 by matching values, then one single-sided scan, one duplex scan and one detected double
  feed): column 4 = ADF sheets (single-sided plus double-sided), 10 = single-sided, 5 = double-sided, 11 = double
  feeds, 6 = paper jams (by value only). They count **sheets**: a duplex print adds one, and a sheet stopped by a
  double feed still counts as scanned (and towards the roller kit). Columns 7 and 8 equalled column 4 throughout.
- **Power settings** under `…1.2.2.3`, in minutes: the sleep timer at `…3.1.1.9.1`, the power-off timer at
  `…3.5.1.4.1` (0 = Off) with its choices at `…3.6.1.2.1.n` (0, 30, 60, 120, 240, 480, 720); changing each in the
  Utility moved only that value. `…3.3.1.3.1` (120) is something else. The **clock** (`DateAndTime`, UTC) is at
  `…3.1.1.11.1`. Glass-dirt detection is not in the tree: switching it changed nothing but the clock.
- Also present and deliberately not read by the library: the last client's host name (`…1.4.2.21`) and the Wi-Fi
  group (network name, access point address).

There is no Printer MIB, no eSCL or IPP, and Web Config needs an administrator password to be set before it shows
anything. SNMP kept answering during a duplex scan (11 reads, all within 0.11 s), and the scan was unaffected.
After 11.5 minutes idle (sleep timer 10 minutes) it still answered, in 0.1–0.2 s, and stayed asleep: SNMP reads
don't wake it (the owner watched the power light). `sysUpTime` is the
network interface's uptime, not the scanner's: it restarted during the session, around when the Utility set the timers.

## Wi-Fi Start (FF-680W)

**Registration.** The FF-680W advertises its model, UUID and availability over Bonjour independently
of the Wi-Fi Start registration. The scanner stores a single receiver name. The Mac uses the
[Windows pairing format](WIFI-START-PROTOCOL.md) with SNMP v1 community `epson` for this binding.
The health reader remains read-only. A nonempty name is preserved byte for byte, including any trailing
period. An empty OCTET STRING means no name. A failed GET does not establish that the slot is empty.

Before a change, check the expected old value, verify the actual FF-680W product with a short
`INFO` session and read the old value again. This reduces the chance of overwriting a concurrent change.
There is no atomic compare-and-swap. Send a single SET and check the echoed binding and a fresh GET.
On a lost SET reply, check with GET before doing anything else. The library limits new names to
15 printable ASCII bytes based on known working examples. The firmware's exact limit is unknown.
On 19 Dec 2026 the Mac registered a temporary receiver on an FF-680W, confirmed the saved value,
then restored and verified the previous name. No sheet was fed in this registration test.

The button uses NetScanMonitor v3 and the scanner's stored destination name. Read it with SNMP v1 GET at
`1.3.6.1.4.1.1248.1.1.3.1.10.2.5.0`. Match the stored name when replying to the scanner's `02 06` multicast
announcement on `239.255.255.253:2968`. The `02 07` response goes to the scanner's UDP port 2968 from an
ephemeral port. It echoes both bytes of the announcement's transaction ID and includes the Mac's IPv4 address
and TCP event port. Use the 24-bit packet length and 16-bit field lengths from the Windows capture.

On the tested FF-680W the MIB-II `udpLocalPort` row for `0.0.0.0:2968`
(`1.3.6.1.2.1.7.5.1.2.0.0.0.0.2968`, SNMP v1 GET, community `public`) returned `noSuchName` when idle
and INTEGER 2968 during Start discovery. While armed, the Mac checks every 300 ms. If a multicast
announcement hasn't arrived, it waits another 80 ms and rechecks before sending direct v3 replies.
The row carries no transaction ID. The observed counter advanced once per press. Try the saved hint
plus one first, allowing for replies still in flight and missed presses, then a window of 32 IDs
starting at 1. Check the row before each reply. Stop on a real announcement, port closure or JobList.
A full window advances only for a subsequent press. The last ID offered can differ from the one
accepted. A port opening alone never starts acquisition.

The scanner posts `JobList` and then `PushScan` with `JobNumberIn` 0 to TCP port 2968. For each request,
open a fresh connection to the configured scanner on TCP 1865. Read the welcome, take a 30-second lock,
send IS job packet `0x2300` (`JOBW` for the list, `JOBR` for job zero) and check the `0xA300` response
(0 or 8 bytes respectively). Require the empty `0xA101` unlock reply before answering OK over TCP 2968.
The [Windows hardware run](WIFI-START-MAC-HANDOFF.md) verified this order. After `PushScanResponse`,
open a normal session with its own lock and scan the full feeder with the caller's settings. Echo `x-uid` and `x-protocol-version` and select the SOAP response by operation
(`JobListResponse`, `PushScanResponse`, or `ScanEndResponse`). Respond to `ScanEnd` while the listener is still
running. The [original Windows traces](WIFI-START-PROTOCOL.md)
confirm the multicast packet layout and the three response names. They excluded TCP 1865. See the
[epson2paperless protocol reference](https://github.com/mtheuma/epson2paperless/blob/b48c45cf3158a1f75844878be31d598ca11772e4/docs/PROTOCOL-REFERENCE.md)
for the observed wire fields and job record. To record this exchange without changing the pairing, see the
[Windows Wi-Fi capture runbook](WINDOWS-WIFI-START-CAPTURE.md).

### Foreground Wi-Fi Start on iOS

On 21 Dec 2026 the [Wi-Fi Start check](../Examples/WiFiStartCheck/README.md) ran in the
foreground on an iPhone 15 Pro Max with iOS 27.3. The iOS 18 build linked PhastPhotoWiFi
and PhastPhotoProtocol, without DriverKit or the multicast entitlement. It used Local Network
access and declared `_scanner._tcp` for Bonjour. The phone discovered one FF-680W, checked
its INFO identity, read a nonempty receiver and verified an explicitly confirmed temporary claim.

The `.unicastOnly` watcher detected UDP 2968 through SNMP and responded directly. Each of two
physical Start jobs completed JobList, JOBW, PushScan, JOBR, duplex acquisition and ScanEnd.
The phone decoded four sides from two sheets, then two sides from one sheet. It discarded the
images. Between batches, cancelling an armed listener released it and a fresh read still showed
the phone's registration. After the second batch an explicit restore verified the original name.
This run did not test clearing an empty slot, concurrent writers or two physical scanners.

## 4. Not covered yet

- Over USB, Stop during a scan.
- The newer TLS network path (`ESNWInterface`).

## Method

The analysis was done with Claude Code and the [REA](https://github.com/morluto/rea) reverse-engineering skill.

1. **Static analysis** of Epson Scan 2 6.7.84 on macOS (`Scanner.framework`, `ScanEngine.framework`): class
   and method names, format strings such as `x%07lX`, `i%07d`, `d%03u`, `h%03X`, and disassembly of
   `-[ESCI2Scanner sendRequest:paramBlock:]`, which writes the 12-byte header and expects a 64-byte reply.
2. **Device configuration** from Epson's model file (USB IDs, command type, capabilities).
3. **Live confirmation** with read-only probes (`INFO`, `CAPA`, `STAT`), then real scans.

No Epson code or data files are included in this project.

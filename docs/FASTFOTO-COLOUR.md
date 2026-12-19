# FF-680W FastFoto colour settings for Swift

Windows FastFoto sent **UG10 plus three custom lookup tables and a UM08
matrix** in the [USB scan described in PROTOCOL.md](PROTOCOL.md#usb).
Selecting `ScanSettings.Gamma.linear` alone reproduces only the first token.

The 11 December 2026 capture contained one matching 996-byte scan parameter
block and one distinct colour configuration. Both axes were 300 dpi, with
24-bit colour (`C024`), duplex JPEG and quality 90. This is a scanner-side
recipe for that configuration. Other resolutions, greyscale, other scanners
and FastFoto's processing after acquisition remain unverified.

## Exact lookup tables

Each table has 256 unsigned bytes indexed by input value `i` from 0 through
255. Start with output equal to the input. Apply the following changes to
the **original index**, inclusive at both ends. These rules reproduce every
byte of the captured tables.

| Four-byte channel word | Changed indices (decimal) | Output there | Sum of all 256 bytes |
|---|---|---|---:|
| `RED ` | 15 through 208 | i + 1 | 32834 |
| `GRN ` | 53 through 142 | i − 1 | 32550 |
| `BLU ` | 53 through 142 | i − 1 | 32550 |

Green and blue are byte-identical. Preserve both tokens. The nine matrix
bytes in wire order are `20 00 00 00 20 00 00 00 20` (hex). Treat this as
an opaque UM08 payload. The capture alone does not establish the scale
of the coefficients or how firmware combines the tables and matrix.

## Swift implementation

Use [ESCI2Parameters](../Sources/PhastPhotoProtocol/ESCI2.swift) to handle
four-byte word padding and binary lengths. This snippet can run in a client
of PhastPhotoProtocol. Omit the self-import inside the module.

```swift
import Foundation
import PhastPhotoProtocol

func appendFastFotoColour(to p: inout ESCI2Parameters) {
    let red = Data((0..<256).map { i in
        UInt8((15...208).contains(i) ? i + 1 : i)
    })
    let greenBlue = Data((0..<256).map { i in
        UInt8((53...142).contains(i) ? i - 1 : i)
    })
    let matrix = Data([0x20, 0, 0, 0, 0x20, 0, 0, 0, 0x20])
    p.append("GMM", .word("UG10"))
    p.append("GMT", .word("RED"), .string(red))
    p.append("GMT", .word("GRN"), .string(greenBlue))
    p.append("GMT", .word("BLU"), .string(greenBlue))
    p.append("CMX", .word("UM08"), .string(matrix))
}
```

In [ScanSettings.parameterBlock(includingBlockSize:)](../Sources/PhastPhotoProtocol/ScanSettings.swift),
add an opt-in profile and call this helper **in place of** the existing GMM
append immediately after JPG. Keep the existing gamma path for all other
profiles, including the default UG18. Make the profile's UG10 override
explicit in the UI. Keep the profile through the retry that omits BSZ.
The tables go to the scanner once per PARA. Applying them again to decoded
JPEG pixels would add a second transform.

## Wire layout and regression checks

Offsets are zero-based, relative to the start of the captured PARA body
(no 12-byte command header). The standalone colour block spans `64..<900`.
The Swift builder orders some other fields differently, so compare the
colour bytes starting at GMM rather than requiring the same absolute offset.

| Body offset | Relative offset | ASCII prefix | Binary data in body | Total bytes |
|---:|---:|---|---|---:|
| 64 | 0 | `#GMMUG10` | none | 8 |
| 72 | 8 | `#GMTRED h100` | `84..<340` | 268 |
| 340 | 276 | `#GMTGRN h100` | `352..<608` | 268 |
| 608 | 544 | `#GMTBLU h100` | `620..<876` | 268 |
| 876 | 812 | `#CMXUM08h009` | `888..<897`, then three zero bytes | 24 |

The space before each `h100` is part of the channel word. Lengths after
`h` are hexadecimal. Pass raw bytes to `.string`. It emits the length and
alignment padding itself. The matrix length excludes its padding. The next
captured token was `#CRP` at 900. A table can contain both NUL and `#`, so
consume the declared length when parsing. Splitting on `#` corrupts the data.

For [protocol tests](../Tests/PhastPhotoProtocolTests/ProtocolTests.swift),
start with an empty builder and assert 836 bytes, or a net increase of 828
over a single GMM token. Check the boundary values and the following SHA-256
digests of **binary bytes**. The complete digest includes all five token
headers and matrix padding, with no CRP or other surrounding bytes.

| Bytes | SHA-256 |
|---|---|
| RED table only | `74e840ae55535316e0c80ae724d6836c83feb4806259fa862ccc7dfdcf8fdf9f` |
| GRN or BLU table only | `b0bdf53d3129700c876eeb9c9a3bd226164d393235a26fd352b28092f4005752` |
| Complete colour block | `94d99ad59e7d9a9aad5d9d826358cb092b7260f0b422463ffea2e6ea15a96dd0` |

On hardware, check PARA acceptance and compare the same colour target with
the existing default and the opt-in profile while keeping other settings
fixed. A byte match establishes what the host sends. It does not establish
visual equivalence to FastFoto's final output.

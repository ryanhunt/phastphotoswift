import Foundation
import ImageIO
import UniformTypeIdentifiers

/// ``ScanProvenance/removingSerialNumber(from:)`` couldn't make a copy that is sure to be without the serial number.
public struct SerialNumberRemovalError: Error, LocalizedError, Equatable, Sendable {
    public init() {}
    public var errorDescription: String? { "The scanner's serial number couldn't be removed from the image." }
}

/// Keeping the scanner's serial number out of files that are shared. ``PrintPipeline`` does this to every file it
/// returns; call it yourself for copies made in another way. (Not in scansnipswift's `ScanProvenance`.)
///
/// It covers the tags a scanner's or camera's own serial number goes in: EXIF `BodySerialNumber`, which
/// ``serialNumber`` writes, and Adobe's XMP `aux:SerialNumber`. It doesn't make a file anonymous: titles, places,
/// maker notes and everything else stay.
extension ScanProvenance {
    static let serialNumberTags = ["exifEX:BodySerialNumber", "aux:SerialNumber"]

    /// Whether any image in the file has a serial number, whatever other metadata it has or lacks.
    /// Throws ``PhotoMetadataError/unreadableImage`` if the file can't be read, which is not a no.
    public static func hasSerialNumber(in data: Data) throws -> Bool { try !serialNumbers(in: data).isEmpty }

    /// What the serial number tags of the file's images say; an empty text for a tag that isn't one.
    private static func serialNumbers(in data: Data) throws -> [String] {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 else {
            throw PhotoMetadataError.unreadableImage
        }
        return (0 ..< CGImageSourceGetCount(source)).flatMap { index in
            guard let metadata = metadataWithSerialNumber(source, at: index) else { return [String]() }
            return serialNumberTags.filter { CGImageMetadataCopyTagWithPath(metadata, nil, $0 as CFString) != nil }
                .map { CGImageMetadataCopyStringValueWithPath(metadata, nil, $0 as CFString) as String? ?? "" }
        }
    }

    /// A copy of the image without the scanner's serial number, checked by reading it back. A file that has none is
    /// returned as it is, byte for byte. The rest of the metadata is kept, and JPEG and PNG pictures aren't encoded again
    /// (a TIFF is, losslessly).
    ///
    /// Throws if the file can't be read or rewritten, or still has a serial number afterwards: don't share it then.
    /// That includes formats other than ``supportedTypes`` and TIFFs of several pages. The errors never contain the serial.
    public static func removingSerialNumber(from data: Data) throws -> Data {
        try removingSerialNumber(from: data) { try ScanProvenance().write(to: $0, removingSerialNumber: true) }
    }

    /// `rewrite` is what takes the tags out; tests give one that doesn't.
    static func removingSerialNumber(from data: Data, rewrite: (Data) throws -> Data) throws -> Data {
        let serials = try serialNumbers(in: data)
        guard !serials.isEmpty else { return data }
        // Only the first image is rewritten, which would drop a TIFF's other pages.
        if let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 1,
           CGImageSourceGetType(source) as String? == UTType.tiff.identifier {
            throw SerialNumberRemovalError()
        }
        let copy = try rewrite(data)
        guard try !hasSerialNumber(in: copy) else { throw SerialNumberRemovalError() }
        // A tag no reader finds can still be in the bytes (``trimmingXMPChunk(ofPNG:)``). A very short text would turn
        // up in a picture's data by chance.
        for serial in serials where serial.utf8.count > 4 && copy.range(of: Data(serial.utf8)) != nil {
            throw SerialNumberRemovalError()
        }
        return copy
    }

    /// ImageIO's metadata copy of a PNG writes the new XMP packet over the old one and leaves the chunk as long as it was,
    /// so the end of a longer old packet, with what was just removed from it, stays in the file (macOS 27.3). Metadata
    /// readers stop at the packet's end and don't show it. This cuts the chunk there.
    static func trimmingXMPChunk(ofPNG png: Data) -> Data {
        let bytes = [UInt8](png)
        func bigEndian(_ value: Int) -> Data { withUnsafeBytes(of: UInt32(truncatingIfNeeded: value).bigEndian) { Data($0) } }
        var out = Data(bytes.prefix(8)), i = 8
        while i + 12 <= bytes.count {
            var length = 0
            for byte in bytes[i ..< i + 4] { length = length << 8 | Int(byte) }
            guard i + 12 + length <= bytes.count else { return png }  // not a PNG as we know it: leave it alone
            let chunk = Data(bytes[(i + 4) ..< (i + 8 + length)])  // type and data, which the checksum covers
            i += 12 + length
            if chunk.starts(with: Data("iTXtXML:com.adobe.xmp\0".utf8)), let end = chunk.range(of: Data("<?xpacket end=".utf8)),
               let close = chunk.range(of: Data("?>".utf8), in: end.upperBound ..< chunk.endIndex), close.upperBound < chunk.endIndex {
                let kept = chunk[..<close.upperBound]
                out.append(bigEndian(kept.count - 4))
                out.append(kept)
                out.append(bigEndian(crc32(kept)))
            } else {
                out.append(contentsOf: bytes[(i - 12 - length) ..< i])
            }
        }
        out.append(contentsOf: bytes[min(i, bytes.count)...])
        return out
    }

    /// The checksum of a PNG chunk.
    static func crc32(_ data: Data) -> Int {
        // Plain statements: Swift 6.3 gives up type-checking this as one expression.
        var crc = UInt32.max
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0 ..< 8 {
                let carry = crc & 1
                crc >>= 1
                if carry == 1 { crc ^= 0xEDB8_8320 }
            }
        }
        return Int(~crc)
    }

    /// The metadata of an image that has a serial number, to edit; nil if it has none.
    static func metadataWithSerialNumber(_ source: CGImageSource, at index: Int = 0) -> CGMutableImageMetadata? {
        guard let metadata = CGImageSourceCopyMetadataAtIndex(source, index, nil),
              let copy = CGImageMetadataCreateMutableCopy(metadata) else { return nil }
        registerAux(copy)
        return serialNumberTags.contains { CGImageMetadataCopyTagWithPath(copy, nil, $0 as CFString) != nil } ? copy : nil
    }
}

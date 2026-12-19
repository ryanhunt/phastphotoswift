import CoreGraphics
import Foundation

public enum ColorProfileError: Error, Equatable, Sendable {
    case malformedJPEG
    case malformedProfile
    case unsupportedColorModel
    case missingSourceProfile
    case conversionFailed
}

/// An RGB ICC profile supplied by an app or read from a JPEG. No implicit device colour space.
public struct RGBProfile: Hashable, Sendable {
    public let data: Data

    public init(data: Data) throws {
        guard data.count >= 132, data.count <= JPEGProfile.chunkSize * 255,
              data.prefix(4).reduce(0, { $0 * 256 + Int($1) }) == data.count,
              data.dropFirst(36).starts(with: "acsp".utf8),
              let space = CGColorSpace(iccData: data as CFData) else {
            throw ColorProfileError.malformedProfile
        }
        guard space.model == .rgb else { throw ColorProfileError.unsupportedColorModel }
        self.data = data
    }

    private init(system name: CFString) {
        data = CGColorSpace(name: name)!.copyICCData()! as Data
    }

    public static let sRGB = RGBProfile(system: CGColorSpace.sRGB)
    public static let displayP3 = RGBProfile(system: CGColorSpace.displayP3)

    /// Reads actual ICC APP2 segments. An inferred ImageIO colour space is not an embedded profile.
    public static func embedded(in jpeg: Data) throws -> RGBProfile? {
        try JPEGProfile(jpeg).profile()
    }
}

/// ICC APP2 segments preceding the first JPEG scan. Preserve every other byte, including other APP2 uses.
struct JPEGProfile {
    static let signature = Data("ICC_PROFILE\0".utf8)
    static let chunkSize = 65535 - 2 - signature.count - 2
    let jpeg: Data
    private var segments: [Range<Int>] = []
    private var insertion: Int

    init(_ jpeg: Data) throws {
        guard jpeg.starts(with: [0xff, 0xd8]) else { throw ColorProfileError.malformedJPEG }
        self.jpeg = jpeg
        var i = jpeg.startIndex + 2
        insertion = i
        while i < jpeg.endIndex {
            guard jpeg[i] == 0xff else { throw ColorProfileError.malformedJPEG }
            while i < jpeg.endIndex && jpeg[i] == 0xff { i += 1 }
            guard i < jpeg.endIndex else { throw ColorProfileError.malformedJPEG }
            let marker = jpeg[i]
            let start = i - 1
            i += 1
            guard jpeg.endIndex - i >= 2 else { throw ColorProfileError.malformedJPEG }
            let length = Int(jpeg[i]) * 256 + Int(jpeg[i + 1])
            guard length >= 2, length <= jpeg.endIndex - i else { throw ColorProfileError.malformedJPEG }
            let end = i + length
            if marker == 0xda { return }
            if marker == 0xe2, jpeg[(i + 2)..<end].starts(with: Self.signature) {
                segments.append(start..<end)
            } else if (marker == 0xe0 || marker == 0xe1) && start == insertion {
                insertion = end
            }
            i = end
        }
        throw ColorProfileError.malformedJPEG
    }

    func profile() throws -> RGBProfile? {
        guard !segments.isEmpty else { return nil }
        var chunks: [Int: Data] = [:]
        for range in segments {
            let i = range.lowerBound + 4 + Self.signature.count
            guard range.upperBound > i + 2, Int(jpeg[i + 1]) == segments.count,
                  (1...segments.count).contains(Int(jpeg[i])), chunks[Int(jpeg[i])] == nil else {
                throw ColorProfileError.malformedProfile
            }
            chunks[Int(jpeg[i])] = jpeg[(i + 2)..<range.upperBound]
        }
        var data = Data()
        for index in 1...segments.count { data.append(chunks[index]!) }
        return try RGBProfile(data: data)
    }

    func replacing(with profile: RGBProfile) -> Data {
        var result = Data(jpeg[..<insertion])
        let data = profile.data
        let count = (data.count + Self.chunkSize - 1) / Self.chunkSize
        for index in 0..<count {
            let start = data.startIndex + index * Self.chunkSize
            let end = min(start + Self.chunkSize, data.endIndex)
            let length = end - start + Self.signature.count + 4
            result.append(contentsOf: [0xff, 0xe2, UInt8(length >> 8), UInt8(length & 255)])
            result.append(Self.signature)
            result.append(contentsOf: [UInt8(index + 1), UInt8(count)])
            result.append(data[start..<end])
        }
        var cursor = insertion
        for range in segments {
            result.append(jpeg[cursor..<range.lowerBound])
            cursor = range.upperBound
        }
        result.append(jpeg[cursor...])
        return result
    }
}

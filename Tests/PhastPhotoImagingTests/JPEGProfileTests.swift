import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import PhastPhotoImaging

@Suite struct JPEGProfileTests {
    @Test func losslessAssignmentAndReplacement() throws {
        let raw = try PhotoOrientation.setRotation(90, in: syntheticJPEG())
        #expect(try RGBProfile.embedded(in: raw) == nil)
        #expect(try RGBImage.decode(raw).iccProfile == nil)
        #expect(try JPEGColorPolicy.preserve.applying(to: raw) == raw)
        let tagged = try JPEGColorPolicy.assign(.displayP3).applying(to: raw)
        #expect(try RGBProfile.embedded(in: tagged) == .displayP3)
        #expect(try RGBImage.decode(tagged).pixels == RGBImage.decode(raw).pixels)
        #expect(try JPEGColorPolicy.convert(to: .displayP3).applying(to: tagged) == tagged)
        let replaced = try JPEGColorPolicy.assign(.sRGB).applying(to: tagged)
        #expect(try RGBProfile.embedded(in: replaced) == .sRGB)
        #expect(PhotoOrientation.rotation(of: replaced) == 90)
        #expect(scanData(of: replaced) == scanData(of: raw))
        #expect(try JPEGColorPolicy.assign(.sRGB).applying(to: replaced) == replaced)
    }

    @Test func thumbnailUsesTheSameProfileAsFullSize() throws {
        let raw = try syntheticJPEG()
        let small = try RGBImage.decode(raw, maxPixelSize: 16)
        #expect(small.iccProfile == nil)
        #expect(throws: ColorProfileError.missingSourceProfile) { try small.converted(to: .sRGB) }
        let tagged = try JPEGColorPolicy.assign(.sRGB).applying(to: raw)
        let preview = try RGBImage.decode(tagged, maxPixelSize: 16)
        #expect(preview.iccProfile == RGBProfile.sRGB.data)
    }

    @Test func conversionNeedsKnownSource() throws {
        let raw = try RGBImage(width: 16, height: 16, fill: RGB(180, 90, 60)).jpegData(quality: 1)
        #expect(throws: ColorProfileError.missingSourceProfile) {
            try JPEGColorPolicy.convert(to: .sRGB).applying(to: raw)
        }
        let tagged = try JPEGColorPolicy.assign(.displayP3).applying(to: raw)
        let policy = JPEGColorPolicy.convert(to: .sRGB, assumingUntagged: .displayP3)
        let result = try policy.applying(to: raw)
        #expect(try RGBProfile.embedded(in: result) == .sRGB)
        let pixel = try RGBImage.decode(result)[8, 8]
        #expect(pixel.r > 188 && pixel.g < 87 && pixel.b < 55)
        let fromTagged = try JPEGColorPolicy.convert(to: .sRGB, assumingUntagged: .sRGB).applying(to: tagged)
        #expect(try RGBImage.decode(fromTagged)[8, 8].distance(to: pixel) < 4)
    }

    @Test func validateProfilesAndHeaders() throws {
        #expect(throws: ColorProfileError.malformedProfile) { try RGBProfile(data: Data([0, 1])) }
        let gray = try #require(CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)?.copyICCData())
        #expect(throws: ColorProfileError.unsupportedColorModel) { try RGBProfile(data: gray as Data) }
        for bytes: [UInt8] in [[], [255, 216, 255], [255, 216, 255, 226, 255, 255]] {
            #expect(throws: ColorProfileError.malformedJPEG) { try RGBProfile.embedded(in: Data(bytes)) }
        }
    }

    @Test func largeProfilePreservesOtherAPP2Segments() throws {
        var data = RGBProfile.displayP3.data
        data.append(Data(repeating: 0, count: 65536))
        let size = UInt32(data.count).bigEndian
        data.replaceSubrange(0..<4, with: withUnsafeBytes(of: size) { Data($0) })
        let profile = try RGBProfile(data: data)
        let raw = try syntheticJPEG()
        let other = Data([255, 226, 0, 6, 77, 80, 70, 0])
        let input = raw.prefix(2) + other + raw.dropFirst(2)
        let result = try JPEGColorPolicy.assign(profile).applying(to: input)
        #expect(try RGBProfile.embedded(in: result) == profile)
        #expect(result.range(of: other) != nil)
        #expect(scanData(of: result) == scanData(of: raw))
    }

    @Test func multipartAndDamagedICC() throws {
        let raw = try syntheticJPEG()
        func segment(_ index: UInt8, _ data: Data) -> Data {
            let size = data.count + 16
            return Data([255, 226, UInt8(size >> 8), UInt8(size & 255)]) + Data("ICC_PROFILE\0".utf8)
                + Data([index, 2]) + data
        }
        let icc = RGBProfile.displayP3.data
        let a = segment(1, icc.prefix(128)), b = segment(2, icc.dropFirst(128))
        func inserting(_ bytes: Data) -> Data { raw.prefix(2) + bytes + raw.dropFirst(2) }
        #expect(try RGBProfile.embedded(in: inserting(b + a)) == .displayP3)
        let split = inserting(a + b)
        #expect(try JPEGColorPolicy.convert(to: .displayP3).applying(to: split) == split)
        for bad in [a, a + a, b + b] {
            let convert = JPEGColorPolicy.convert(to: .sRGB, assumingUntagged: .displayP3)
            #expect(throws: ColorProfileError.malformedProfile) { try convert.applying(to: inserting(bad)) }
            #expect(throws: ColorProfileError.malformedProfile) { try RGBProfile.embedded(in: inserting(bad)) }
        }
    }
}

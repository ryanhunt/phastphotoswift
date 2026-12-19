import CoreGraphics
import Foundation
import ImageIO

/// Colour management for RGB JPEGs. The original scan is never modified.
public enum JPEGColorPolicy: Equatable, Sendable {
    /// Keep the input, including any existing colour information.
    case preserve
    /// Replace or add an ICC profile without changing the compressed pixels.
    case assign(RGBProfile)
    /// Convert from the embedded profile. Only use the fallback when there is no ICC profile.
    case convert(to: RGBProfile, assumingUntagged: RGBProfile? = nil)

    /// Apply this policy to an existing JPEG. Only conversion needs a JPEG encode.
    public func applying(to jpeg: Data) throws -> Data {
        switch self {
        case .preserve: return jpeg
        case .assign(let profile):
            try Self.requireRGB(jpeg)
            return try JPEGProfile(jpeg).replacing(with: profile)
        case .convert:
            return try process(jpeg, crop: false).jpeg
        }
    }

    private static func requireRGB(_ jpeg: Data) throws {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let model = properties[kCGImagePropertyColorModel] as? String else {
            throw ColorProfileError.malformedJPEG
        }
        guard model == kCGImagePropertyColorModelRGB as String else {
            throw ColorProfileError.unsupportedColorModel
        }
    }

    /// Work in stored orientation. Share one JPEG encode between software crop and colour conversion.
    package func process(_ jpeg: Data, crop: Bool) throws -> (image: RGBImage, jpeg: Data) {
        let profile: RGBProfile?
        let destination: RGBProfile?
        switch self {
        case .preserve:
            profile = nil
            destination = nil
        case .assign(let assigned):
            try Self.requireRGB(jpeg)
            profile = assigned
            destination = nil
        case .convert(let target, let fallback):
            try Self.requireRGB(jpeg)
            guard let source = try RGBProfile.embedded(in: jpeg) ?? fallback else {
                throw ColorProfileError.missingSourceProfile
            }
            profile = source
            destination = target
        }
        var image = try RGBImage.decode(jpeg)
        if crop { image = AutoCrop.crop(image).image }
        if let profile {
            let alreadyTagged = image.iccProfile == profile.data
            image.iccProfile = profile.data
            if let destination, destination != profile {
                image = try image.converted(to: destination)
            } else if !crop {
                // Keep even the original segment order and boundaries for a no-op conversion.
                if alreadyTagged { return (image, jpeg) }
                return (image, try JPEGProfile(jpeg).replacing(with: profile))
            }
        } else if !crop {
            return (image, jpeg)
        }
        return (image, try image.jpegData(copyingMetadataFrom: jpeg))
    }
}

extension RGBImage {
    /// Convert RGB samples using their current ICC profile. Set `iccProfile` first for untagged pixels.
    public func converted(to destination: RGBProfile) throws -> RGBImage {
        guard let iccProfile else { throw ColorProfileError.missingSourceProfile }
        let source = try RGBProfile(data: iccProfile)
        if source == destination { return self }
        guard let space = CGColorSpace(iccData: destination.data as CFData),
              let context = Self.context(width: width, height: height, space: space) else {
            throw ColorProfileError.conversionFailed
        }
        context.draw(cgImage(), in: CGRect(x: 0, y: 0, width: width, height: height))
        return Self.read(context, width: width, height: height, iccProfile: destination.data)
    }
}

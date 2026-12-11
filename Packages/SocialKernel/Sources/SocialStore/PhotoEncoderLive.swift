import Foundation
import CoreGraphics
import CryptoKit
import ImageIO
import ComposableArchitecture
import SocialKernel

extension PhotoEncoder: DependencyKey {
    public static let liveValue = PhotoEncoder.live
}

extension PhotoEncoder {
    /// The encoder the app uses: ImageIO and CoreGraphics only, so it builds for macOS and iOS.
    public static let live = PhotoEncoder(encode: { source, limits in
        LivePhotoEncoding.encode(source, limits: limits)
    })
}

/// How a picked image becomes tiers.
///
/// - Every tier is drawn from the source with its orientation applied, flattened onto white, in
///   sRGB, and written as a baseline JPEG from the bare pixels, so nothing the source's file said
///   about itself is carried over. What ImageIO adds on its own (an Exif block with the pixel size,
///   a colour profile) is then cut out of the file: only the JFIF header and the picture remain.
/// - A tier is never larger than the source. `thumb` is always made; `screen` only when the source
///   is larger than `thumb`'s side; `full` only when it is larger than `screen`'s. So a tier that
///   would equal the one below it is left out.
/// - To fit a tier's byte cap, quality steps down from 0.8 to 0.3; if that is not enough the side
///   shrinks by 15% and the qualities are tried again.
/// - The placeholder is the ThumbHash of a copy at most 100 pixels on its longest side.
enum LivePhotoEncoding {
    /// Tried in order at each size.
    static let qualities: [Double] = [0.8, 0.7, 0.6, 0.5, 0.4, 0.3]
    /// Each shrink keeps this share of the side.
    static let shrink = 0.85
    /// No tier is made smaller than this on its longest side; a cap that cannot be met there gives
    /// no photo.
    static let smallestSide = 16

    static func encode(_ source: Data, limits: MediaLimits) -> EncodedPhoto? {
        guard let image = CGImageSourceCreateWithData(source as CFData, nil),
              CGImageSourceGetCount(image) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              let pixelWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let pixelHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              pixelWidth > 0, pixelHeight > 0 else { return nil }
        let longest = max(pixelWidth, pixelHeight)

        var specs = [limits.thumb]
        if longest > limits.thumb.side { specs.append(limits.screen) }
        if longest > limits.screen.side { specs.append(limits.full) }

        var tiers: [MediaTier] = []
        var blobs: [BlobID: Data] = [:]
        var largest: (width: Int, height: Int)?
        for spec in specs {
            guard let made = tier(spec, from: image, sourceSide: longest) else { return nil }
            let id = Data(SHA256.hash(data: made.bytes))
            tiers.append(MediaTier(name: spec.name, hash: id, size: made.bytes.count, type: MediaTier.jpeg))
            blobs[id] = made.bytes
            largest = (made.width, made.height)
        }
        guard let largest, let small = pixels(of: image, side: min(ThumbHash.maxSide, longest)) else { return nil }
        let placeholder = ThumbHash.encode(rgba: small.rgba, width: small.width, height: small.height)
        guard !placeholder.isEmpty else { return nil }
        return EncodedPhoto(
            item: MediaItem(w: largest.width, h: largest.height, ph: placeholder, tiers: tiers),
            blobs: blobs)
    }

    /// One tier's file and its pixel size: the largest side and best quality that fit the cap.
    static func tier(_ spec: TierSpec, from image: CGImageSource, sourceSide: Int)
        -> (bytes: Data, width: Int, height: Int)? {
        var side = min(spec.side, sourceSide)
        while side >= min(smallestSide, sourceSide) {
            guard let picture = flattened(image, side: side) else { return nil }
            for quality in qualities {
                guard let bytes = jpeg(picture, quality: quality) else { return nil }
                if bytes.count <= spec.maxBytes { return (bytes, picture.width, picture.height) }
            }
            let smaller = Int((Double(side) * shrink).rounded(.down))
            side = min(smaller, side - 1)
        }
        return nil
    }

    /// The source at most `side` pixels on its longest side, orientation applied, opaque (drawn
    /// over white), 8-bit sRGB.
    static func flattened(_ image: CGImageSource, side: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let scaled = CGImageSourceCreateThumbnailAtIndex(image, 0, options as CFDictionary),
              let context = context(width: scaled.width, height: scaled.height) else { return nil }
        let frame = CGRect(x: 0, y: 0, width: scaled.width, height: scaled.height)
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(frame)
        context.interpolationQuality = .high
        context.draw(scaled, in: frame)
        return context.makeImage()
    }

    /// Opaque RGBA of the source at most `side` pixels on its longest side, rows top to bottom.
    static func pixels(of image: CGImageSource, side: Int) -> (rgba: [UInt8], width: Int, height: Int)? {
        guard let picture = flattened(image, side: side),
              let context = context(width: picture.width, height: picture.height) else { return nil }
        context.draw(picture, in: CGRect(x: 0, y: 0, width: picture.width, height: picture.height))
        guard let base = context.data else { return nil }
        let count = picture.width * picture.height * 4
        var rgba = [UInt8](UnsafeRawBufferPointer(start: base, count: count))
        // The context's fourth byte is padding; the picture is opaque.
        var index = 3
        while index < count {
            rgba[index] = 255
            index += 4
        }
        return (rgba, picture.width, picture.height)
    }

    /// An 8-bit sRGB bitmap with no alpha, rows of exactly `width * 4` bytes.
    static func context(width: Int, height: Int) -> CGContext? {
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                         space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    }

    /// `picture` as a JPEG holding nothing but the JFIF header and the picture.
    static func jpeg(_ picture: CGImage, quality: Double) -> Data? {
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(destination, picture, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return strippingMetadata(out as Data)
    }

    /// A JPEG without its metadata segments: every APPn except APP0 (JFIF) and APP14 (Adobe, which
    /// says how the colours are stored), and every comment, is removed. nil when `jpeg` is not a
    /// JPEG this can walk.
    static func strippingMetadata(_ jpeg: Data) -> Data? {
        let bytes = [UInt8](jpeg)
        guard bytes.count >= 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return nil }
        var out: [UInt8] = [0xFF, 0xD8]
        out.reserveCapacity(bytes.count)
        var index = 2
        while index + 4 <= bytes.count {
            guard bytes[index] == 0xFF else { return nil }
            let marker = bytes[index + 1]
            if marker == 0xFF {   // fill byte
                index += 1
                continue
            }
            let length = Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
            guard length >= 2, index + 2 + length <= bytes.count else { return nil }
            if marker == 0xDA {
                // Start of scan: the picture runs from here to the end.
                out.append(contentsOf: bytes[index...])
                return Data(out)
            }
            let isApp = (0xE0...0xEF).contains(marker)
            let keep = marker == 0xE0 || marker == 0xEE || !(isApp || marker == 0xFE)
            if keep {
                out.append(contentsOf: bytes[index..<(index + 2 + length)])
            }
            index += 2 + length
        }
        return nil
    }
}

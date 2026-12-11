import Foundation
import CoreGraphics
import CryptoKit
import ImageIO
import Testing
import SocialKernel
@testable import SocialStore

/// The live encoder (ImageIO), on pictures made here with CoreGraphics. No photo library, no files.
@Suite struct PhotoEncoderTests {
    let limits = MediaLimits.standard
    let encoder = PhotoEncoder.live

    // MARK: Making pictures

    /// A picture from opaque RGBA bytes, rows top to bottom.
    func image(_ rgba: [UInt8], _ width: Int, _ height: Int) throws -> CGImage {
        let provider = try #require(CGDataProvider(data: Data(rgba) as CFData))
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        return try #require(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    /// A smooth picture: easy to compress, like a clear sky.
    func smooth(_ width: Int, _ height: Int) throws -> CGImage {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let green = UInt8(y * 255 / max(1, height - 1))
            for x in 0..<width {
                let index = (y * width + x) * 4
                rgba[index] = UInt8(x * 255 / max(1, width - 1))
                rgba[index + 1] = green
                rgba[index + 2] = 120
            }
        }
        return try image(rgba, width, height)
    }

    /// Random pixels: the hardest picture to compress.
    func noise(_ width: Int, _ height: Int) throws -> CGImage {
        var state: UInt64 = 0x2545_F491_4F6C_DD1D
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        rgba.withUnsafeMutableBufferPointer { buffer in
            var index = 0
            while index < buffer.count {
                state ^= state << 13
                state ^= state >> 7
                state ^= state << 17
                buffer[index] = UInt8(truncatingIfNeeded: state)
                buffer[index + 1] = UInt8(truncatingIfNeeded: state >> 8)
                buffer[index + 2] = UInt8(truncatingIfNeeded: state >> 16)
                index += 4
            }
        }
        return try image(rgba, width, height)
    }

    /// `picture` as an image file of `type`, with `properties` written into it.
    func file(_ picture: CGImage, type: String = "public.png", properties: [CFString: Any] = [:]) throws -> Data {
        let out = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(out, type as CFString, 1, nil))
        CGImageDestinationAddImage(destination, picture, properties as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        return out as Data
    }

    // MARK: Reading what came out

    struct Decoded {
        var width: Int
        var height: Int
        var rgba: [UInt8]
        var properties: [CFString: Any]

        func pixel(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int) {
            let index = (y * width + x) * 4
            return (Int(rgba[index]), Int(rgba[index + 1]), Int(rgba[index + 2]))
        }
    }

    /// The file as stored: its pixels with no orientation applied, and what it says about itself.
    func decode(_ bytes: Data) throws -> Decoded {
        let source = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
        let picture = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: picture.width, height: picture.height, bitsPerComponent: 8,
            bytesPerRow: picture.width * 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(picture, in: CGRect(x: 0, y: 0, width: picture.width, height: picture.height))
        let base = try #require(context.data)
        let rgba = [UInt8](UnsafeRawBufferPointer(start: base, count: picture.width * picture.height * 4))
        return Decoded(width: picture.width, height: picture.height, rgba: rgba, properties: properties)
    }

    /// The marker of every segment before the picture data in a JPEG.
    func segments(_ jpeg: Data) throws -> [UInt8] {
        let bytes = [UInt8](jpeg)
        try #require(bytes.count > 4 && bytes[0] == 0xFF && bytes[1] == 0xD8)
        var markers: [UInt8] = []
        var index = 2
        while index + 4 <= bytes.count {
            try #require(bytes[index] == 0xFF)
            let marker = bytes[index + 1]
            markers.append(marker)
            if marker == 0xDA { return markers }
            index += 2 + (Int(bytes[index + 2]) << 8 | Int(bytes[index + 3]))
        }
        Issue.record("no picture data in the JPEG")
        return markers
    }

    func bytes(of name: String, in photo: EncodedPhoto) throws -> Data {
        let tier = try #require(photo.item.tier(name))
        return try #require(photo.blobs[tier.hash])
    }

    // MARK: Tiers

    @Test func aLargePhotoGivesThreeTiersWithinTheirCaps() async throws {
        // A clear picture: every tier at its full side, the shape kept.
        let clear = try #require(await encoder.encode(try file(try smooth(3_000, 2_000)), limits))
        #expect(clear.item.tiers.map(\.name) == ["thumb", "screen", "full"])
        for (spec, size) in [(limits.thumb, (320, 213)), (limits.screen, (1_600, 1_067)), (limits.full, (2_560, 1_707))] {
            let tier = try #require(clear.item.tier(spec.name))
            let decoded = try decode(try bytes(of: spec.name, in: clear))
            #expect(decoded.width == size.0, "\(spec.name)")
            #expect(abs(decoded.height - size.1) <= 1, "\(spec.name)")
            #expect(tier.size <= spec.maxBytes, "\(spec.name)")
        }
        #expect(clear.item.w == 2_560)
        #expect(abs(clear.item.h - 1_707) <= 1)

        // A picture that does not compress: three tiers still, every one within its cap.
        let hard = try #require(await encoder.encode(try file(try noise(3_000, 2_000), type: "public.jpeg"), limits))
        #expect(hard.item.tiers.map(\.name) == ["thumb", "screen", "full"])
        for spec in limits.tiers {
            let tier = try #require(hard.item.tier(spec.name))
            let data = try bytes(of: spec.name, in: hard)
            #expect(data.count <= spec.maxBytes, "\(spec.name): \(data.count)")
            #expect(tier.size == data.count)
            let decoded = try decode(data)
            #expect(max(decoded.width, decoded.height) <= spec.side)
        }
        let full = try decode(try bytes(of: "full", in: hard))
        #expect(hard.item.w == full.width)
        #expect(hard.item.h == full.height)
    }

    @Test func aTinyPhotoGivesOneTierAndIsNotEnlarged() async throws {
        let tiny = try #require(await encoder.encode(try file(try smooth(200, 150)), limits))
        #expect(tiny.item.tiers.map(\.name) == ["thumb"])
        #expect(tiny.blobs.count == 1)
        let decoded = try decode(try bytes(of: "thumb", in: tiny))
        #expect(decoded.width == 200)
        #expect(decoded.height == 150)
        #expect(tiny.item.w == 200)
        #expect(tiny.item.h == 150)

        // Exactly the thumbnail's side is still one tier; one pixel more is two.
        let atSide = try #require(await encoder.encode(try file(try smooth(320, 200)), limits))
        #expect(atSide.item.tiers.map(\.name) == ["thumb"])
        #expect(atSide.item.w == 320)
        let over = try #require(await encoder.encode(try file(try smooth(200, 321)), limits))
        #expect(over.item.tiers.map(\.name) == ["thumb", "screen"])
        #expect(over.item.h == 321)
    }

    @Test func aMediumPhotoGivesTwoTiers() async throws {
        let medium = try #require(await encoder.encode(try file(try smooth(1_000, 800)), limits))
        #expect(medium.item.tiers.map(\.name) == ["thumb", "screen"])
        let thumb = try decode(try bytes(of: "thumb", in: medium))
        #expect(thumb.width == 320)
        #expect(thumb.height == 256)
        // The larger tier is the picture's own size, not 1,600.
        let screen = try decode(try bytes(of: "screen", in: medium))
        #expect(screen.width == 1_000)
        #expect(screen.height == 800)
        #expect(medium.item.w == 1_000)
        #expect(medium.item.h == 800)

        // Exactly the screen tier's side is still two tiers; one pixel more is three.
        let atSide = try #require(await encoder.encode(try file(try smooth(1_600, 900)), limits))
        #expect(atSide.item.tiers.map(\.name) == ["thumb", "screen"])
        let over = try #require(await encoder.encode(try file(try smooth(1_601, 900)), limits))
        #expect(over.item.tiers.map(\.name) == ["thumb", "screen", "full"])
        #expect(over.item.w == 1_601)
    }

    @Test func aNoisyPhotoStillFitsItsCap() async throws {
        // Caps so small that lowering quality is not enough: the side has to shrink too.
        var small = limits
        small.thumb.maxBytes = 1_500
        small.screen.maxBytes = 6_000
        let photo = try #require(await encoder.encode(try file(try noise(400, 300), type: "public.jpeg"), small))
        #expect(photo.item.tiers.map(\.name) == ["thumb", "screen"])
        let thumb = try bytes(of: "thumb", in: photo)
        let screen = try bytes(of: "screen", in: photo)
        #expect(thumb.count <= 1_500)
        #expect(screen.count <= 6_000)
        let thumbPixels = try decode(thumb)
        let screenPixels = try decode(screen)
        #expect(thumbPixels.width < 320)
        #expect(thumbPixels.width >= 16)
        #expect(screenPixels.width < 400)
        #expect(screenPixels.width > thumbPixels.width)
        // Still the picture's shape, and the post says the size the largest tier really has.
        #expect(abs(Double(screenPixels.width) / Double(screenPixels.height) - 4.0 / 3.0) < 0.05)
        #expect(photo.item.w == screenPixels.width)
        #expect(photo.item.h == screenPixels.height)
        #expect(photo.item.isValid)
    }

    // MARK: What the files hold

    @Test func orientationIsAppliedToPixels() async throws {
        // Stored 200 x 100, red on the left and blue on the right, marked "rotate a quarter turn
        // clockwise to show" (orientation 6): shown, it is 100 x 200 with red on top.
        var rgba = [UInt8](repeating: 255, count: 200 * 100 * 4)
        for y in 0..<100 {
            for x in 0..<200 {
                let index = (y * 200 + x) * 4
                rgba[index] = x < 100 ? 230 : 20
                rgba[index + 1] = 20
                rgba[index + 2] = x < 100 ? 20 : 230
            }
        }
        let source = try file(try image(rgba, 200, 100), type: "public.jpeg",
                              properties: [kCGImagePropertyOrientation: 6])
        let stored = try decode(source)
        try #require(stored.width == 200)
        try #require((stored.properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue == 6)

        let photo = try #require(await encoder.encode(source, limits))
        #expect(photo.item.w == 100)
        #expect(photo.item.h == 200)
        let thumb = try decode(try bytes(of: "thumb", in: photo))
        try #require(thumb.width == 100)
        try #require(thumb.height == 200)
        let top = thumb.pixel(50, 40)
        let bottom = thumb.pixel(50, 160)
        #expect(top.r > 180 && top.b < 80, "top \(top)")
        #expect(bottom.b > 180 && bottom.r < 80, "bottom \(bottom)")
        // Nothing is left for a viewer to rotate.
        let orientation = (thumb.properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue
        #expect(orientation == nil || orientation == 1)
        // The placeholder is of the picture as shown: taller than wide, red above blue.
        let placeholder = try #require(ThumbHash.decode(photo.item.ph))
        #expect(placeholder.height > placeholder.width)
        let above = (placeholder.width / 2 + placeholder.width * 2) * 4
        let below = (placeholder.width / 2 + placeholder.width * (placeholder.height - 3)) * 4
        #expect(placeholder.rgba[above] > placeholder.rgba[above + 2])
        #expect(placeholder.rgba[below] < placeholder.rgba[below + 2])
    }

    @Test func noMetadataSurvives() async throws {
        let properties: [CFString: Any] = [
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifLensModel: "SecretLens 50mm",
                kCGImagePropertyExifUserComment: "taken at home",
                kCGImagePropertyExifDateTimeOriginal: "2026:12:01 08:30:00",
            ] as [CFString: Any],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 51.5007,
                kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 0.1246,
                kCGImagePropertyGPSLongitudeRef: "W",
            ] as [CFString: Any],
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "CameraCo",
                kCGImagePropertyTIFFModel: "Phone 9",
            ] as [CFString: Any],
        ]
        let source = try file(try smooth(1_700, 1_200), type: "public.jpeg", properties: properties)
        // The source really carries them.
        let stored = try decode(source)
        try #require(stored.properties[kCGImagePropertyGPSDictionary] != nil)
        let exif = try #require(stored.properties[kCGImagePropertyExifDictionary] as? [CFString: Any])
        try #require(exif[kCGImagePropertyExifLensModel] as? String == "SecretLens 50mm")
        try #require(source.range(of: Data("SecretLens".utf8)) != nil)
        try #require(try segments(source).contains(0xE1))

        let photo = try #require(await encoder.encode(source, limits))
        #expect(photo.item.tiers.map(\.name) == ["thumb", "screen", "full"])
        for tier in photo.item.tiers {
            let data = try #require(photo.blobs[tier.hash])
            let decoded = try decode(data)
            #expect(decoded.properties[kCGImagePropertyGPSDictionary] == nil, "\(tier.name)")
            #expect(decoded.properties[kCGImagePropertyExifDictionary] == nil, "\(tier.name)")
            #expect(decoded.properties[kCGImagePropertyTIFFDictionary] == nil, "\(tier.name)")
            #expect(decoded.properties[kCGImagePropertyIPTCDictionary] == nil, "\(tier.name)")
            // In the file itself: no segment but the JFIF header (E0) and the picture's own tables
            // (quantisation DB, frame C0/C2, Huffman C4, restart interval DD, scan DA).
            let markers = try segments(data)
            #expect(markers.first == 0xE0, "\(tier.name)")
            #expect(markers.allSatisfy { [0xE0, 0xDB, 0xC0, 0xC2, 0xC4, 0xDD, 0xDA].contains($0) },
                    "\(tier.name): \(markers.map { String($0, radix: 16) })")
            for secret in ["SecretLens", "taken at home", "CameraCo", "Phone 9", "2026:12:01"] {
                #expect(data.range(of: Data(secret.utf8)) == nil, "\(tier.name) holds \(secret)")
            }
        }
    }

    @Test func hashesMatchTheBytes() async throws {
        let photo = try #require(await encoder.encode(try file(try smooth(2_000, 1_500)), limits))
        #expect(photo.item.isValid)
        #expect(photo.item.tiers.count == 3)
        #expect(photo.blobs.count == 3)
        for tier in photo.item.tiers {
            let data = try #require(photo.blobs[tier.hash], "\(tier.name)")
            #expect(Data(SHA256.hash(data: data)) == tier.hash, "\(tier.name)")
            #expect(tier.hash.count == 32)
            #expect(tier.size == data.count, "\(tier.name)")
            #expect(tier.type == "image/jpeg")
            #expect(data.prefix(2) == Data([0xFF, 0xD8]))
            #expect((try? decode(data)) != nil, "\(tier.name) does not decode")
        }
    }

    @Test func thePlaceholderShowsThePicture() async throws {
        // Orange, 300 x 200.
        var rgba = [UInt8](repeating: 255, count: 300 * 200 * 4)
        for index in stride(from: 0, to: rgba.count, by: 4) {
            rgba[index] = 240
            rgba[index + 1] = 140
            rgba[index + 2] = 30
        }
        let photo = try #require(await encoder.encode(try file(try image(rgba, 300, 200)), limits))
        #expect(MediaItem.placeholderBytes.contains(photo.item.ph.count))
        let placeholder = try #require(ThumbHash.decode(photo.item.ph))
        #expect(placeholder.width > placeholder.height)
        let middle = (placeholder.width / 2 + placeholder.width * (placeholder.height / 2)) * 4
        #expect(abs(Int(placeholder.rgba[middle]) - 240) <= 24)
        #expect(abs(Int(placeholder.rgba[middle + 1]) - 140) <= 24)
        #expect(abs(Int(placeholder.rgba[middle + 2]) - 30) <= 24)
    }

    @Test func garbageGivesNil() async throws {
        #expect(await encoder.encode(Data(), limits) == nil)
        #expect(await encoder.encode(Data("this is not a picture".utf8), limits) == nil)
        #expect(await encoder.encode(Data((0..<4_096).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }), limits) == nil)
        // The start of a real JPEG and nothing after it.
        let real = try file(try smooth(400, 300), type: "public.jpeg")
        #expect(await encoder.encode(real.prefix(64), limits) == nil)
        #expect(await encoder.encode(real, limits) != nil)
    }
}

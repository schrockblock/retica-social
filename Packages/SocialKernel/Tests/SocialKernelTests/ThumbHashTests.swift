import Foundation
import Testing
@testable import SocialKernel

/// The placeholder: a port of the public-domain ThumbHash reference.
@Suite struct ThumbHashTests {
    /// `width` x `height` opaque pixels, each from `colour(x, y)`.
    func picture(_ width: Int, _ height: Int, _ colour: (Int, Int) -> (UInt8, UInt8, UInt8)) -> [UInt8] {
        var rgba: [UInt8] = []
        rgba.reserveCapacity(width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let (r, g, b) = colour(x, y)
                rgba += [r, g, b, 255]
            }
        }
        return rgba
    }

    @Test func roundTripsASolidColourWithinTolerance() throws {
        for colour in [(200, 80, 40), (10, 120, 230), (255, 255, 255), (0, 0, 0), (128, 128, 128)] {
            let rgba = picture(40, 40) { _, _ in (UInt8(colour.0), UInt8(colour.1), UInt8(colour.2)) }
            let decoded = try #require(ThumbHash.decode(ThumbHash.encode(rgba: rgba, width: 40, height: 40)))
            #expect(decoded.rgba.count == decoded.width * decoded.height * 4)
            for pixel in stride(from: 0, to: decoded.rgba.count, by: 4) {
                // The constant terms are kept in 6 bits each: within 16 of 255 per channel.
                #expect(abs(Int(decoded.rgba[pixel]) - colour.0) <= 16, "red of \(colour)")
                #expect(abs(Int(decoded.rgba[pixel + 1]) - colour.1) <= 16, "green of \(colour)")
                #expect(abs(Int(decoded.rgba[pixel + 2]) - colour.2) <= 16, "blue of \(colour)")
                #expect(decoded.rgba[pixel + 3] == 255)
            }
        }
    }

    /// A picture dark on the left and light on the right decodes dark on the left and light on the
    /// right: the varying terms are carried, not only the average.
    @Test func keepsTheShapeOfThePicture() throws {
        let rgba = picture(60, 40) { x, _ in x < 30 ? (20, 20, 20) : (230, 230, 230) }
        let decoded = try #require(ThumbHash.decode(ThumbHash.encode(rgba: rgba, width: 60, height: 40)))
        let row = decoded.height / 2
        let left = Int(decoded.rgba[(row * decoded.width + 2) * 4])
        let right = Int(decoded.rgba[(row * decoded.width + decoded.width - 3) * 4])
        #expect(left < 90)
        #expect(right > 165)
    }

    @Test func keepsTheAspectRatio() throws {
        func size(_ width: Int, _ height: Int) throws -> (width: Int, height: Int) {
            let rgba = picture(width, height) { x, y in (UInt8(x * 2), UInt8(y * 2), 90) }
            let decoded = try #require(ThumbHash.decode(ThumbHash.encode(rgba: rgba, width: width, height: height)))
            return (decoded.width, decoded.height)
        }
        let wide = try size(100, 50)
        #expect(wide.width == 32)
        #expect(abs(Double(wide.width) / Double(wide.height) - 2) < 0.3)
        let tall = try size(50, 100)
        #expect(tall.height == 32)
        #expect(abs(Double(tall.height) / Double(tall.width) - 2) < 0.3)
        let square = try size(64, 64)
        #expect(square.width == 32)
        #expect(square.height == 32)
    }

    @Test func isAtMostSixtyFourBytes() {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next() -> UInt8 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return UInt8(truncatingIfNeeded: state >> 24)
        }
        for (width, height) in [(100, 100), (100, 1), (1, 100), (100, 37), (3, 2), (1, 1)] {
            var opaque = [UInt8](repeating: 0, count: width * height * 4)
            for index in opaque.indices { opaque[index] = index % 4 == 3 ? 255 : next() }
            let hash = ThumbHash.encode(rgba: opaque, width: width, height: height)
            #expect((5...64).contains(hash.count), "\(width)x\(height) opaque: \(hash.count)")
            #expect(MediaItem.placeholderBytes.contains(hash.count))
            #expect(ThumbHash.decode(hash) != nil, "\(width)x\(height) opaque")

            var clear = opaque
            for index in clear.indices where index % 4 == 3 { clear[index] = next() }
            let withAlpha = ThumbHash.encode(rgba: clear, width: width, height: height)
            #expect((6...64).contains(withAlpha.count), "\(width)x\(height) with alpha: \(withAlpha.count)")
            #expect(ThumbHash.decode(withAlpha) != nil, "\(width)x\(height) with alpha")
        }
        // The largest hashes: a square, 24 bytes opaque and 25 with alpha.
        let opaque = [UInt8](repeating: 255, count: 100 * 100 * 4)
        #expect(ThumbHash.encode(rgba: opaque, width: 100, height: 100).count == 24)
        let translucent = [UInt8](repeating: 200, count: 100 * 100 * 4)
        #expect(ThumbHash.encode(rgba: translucent, width: 100, height: 100).count == 25)
    }

    @Test func aPictureOutsideOneHundredPixelsGivesNoHash() {
        #expect(ThumbHash.encode(rgba: [UInt8](repeating: 255, count: 101 * 4), width: 101, height: 1).isEmpty)
        #expect(ThumbHash.encode(rgba: [], width: 0, height: 0).isEmpty)
        #expect(ThumbHash.encode(rgba: [1, 2, 3], width: 1, height: 1).isEmpty)
    }

    @Test func garbageDoesNotDecode() throws {
        #expect(ThumbHash.decode(Data()) == nil)
        #expect(ThumbHash.decode(Data([1, 2, 3, 4])) == nil)
        let rgba = picture(40, 30) { x, y in (UInt8(x * 6), UInt8(y * 8), 128) }
        let good = ThumbHash.encode(rgba: rgba, width: 40, height: 30)
        #expect(ThumbHash.decode(good) != nil)
        // Cut short, or with bytes its header does not call for.
        #expect(ThumbHash.decode(good.dropLast()) == nil)
        #expect(ThumbHash.decode(good.prefix(5)) == nil)
        #expect(ThumbHash.decode(good + Data([0])) == nil)
        // A header that says the picture has no shape (zero terms on one side).
        var shapeless = [UInt8](good)
        shapeless[3] &= 0xF8
        #expect(ThumbHash.decode(Data(shapeless)) == nil)
        #expect(ThumbHash.decode(Data(repeating: 0, count: 24)) == nil)
    }
}

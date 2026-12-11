import Foundation
import Testing
@testable import SocialKernel

@Suite struct PhotoLayoutTests {
    let gap = PhotoLayout.spacing

    func close(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.001 }

    @Test func oneWideOneTallOneCapped() {
        // Wide: its own shape.
        #expect(PhotoLayout.frames(count: 1, aspect: 2, width: 300) == [CGRect(x: 0, y: 0, width: 300, height: 150)])
        // Tall, under the cap: its own shape.
        let tall = PhotoLayout.frames(count: 1, aspect: 0.9, width: 300)
        #expect(tall.count == 1)
        #expect(close(tall[0].height, 300 / 0.9))
        #expect(tall[0].width == 300)
        // Exactly at the cap (4:5): its own shape, which is the cap.
        let atCap = PhotoLayout.frames(count: 1, aspect: 0.8, width: 300)
        #expect(atCap.count == 1)
        #expect(close(atCap[0].height, 375))
        // Taller than the cap: cut off at 1.25 x width.
        #expect(PhotoLayout.frames(count: 1, aspect: 0.5, width: 300) == [CGRect(x: 0, y: 0, width: 300, height: 375)])
        #expect(PhotoLayout.frames(count: 1, aspect: 0.79, width: 300) == [CGRect(x: 0, y: 0, width: 300, height: 375)])
    }

    /// A very wide photo is not a sliver, and a photo that claims no shape is a square.
    @Test func aPanoramaKeepsAThirdOfTheWidthAndNoShapeIsASquare() {
        #expect(PhotoLayout.frames(count: 1, aspect: 3, width: 300) == [CGRect(x: 0, y: 0, width: 300, height: 100)])
        #expect(PhotoLayout.frames(count: 1, aspect: 10, width: 300) == [CGRect(x: 0, y: 0, width: 300, height: 100)])
        for shapeless in [0, -1, CGFloat.nan, CGFloat.infinity] {
            #expect(PhotoLayout.frames(count: 1, aspect: shapeless, width: 300)
                    == [CGRect(x: 0, y: 0, width: 300, height: 300)])
        }
    }

    @Test func twoShareTheWidth() {
        let frames = PhotoLayout.frames(count: 2, aspect: 2, width: 302)
        #expect(frames.count == 2)
        #expect(frames[0] == CGRect(x: 0, y: 0, width: 150, height: 150))
        #expect(frames[1] == CGRect(x: 152, y: 0, width: 150, height: 150))
        #expect(frames[0].width + gap + frames[1].width == 302)
    }

    @Test func threeIsOneAndTwo() {
        let frames = PhotoLayout.frames(count: 3, aspect: 1, width: 302)
        #expect(frames.count == 3)
        let (tall, upper, lower) = (frames[0], frames[1], frames[2])
        // One tall on the left, the full height of the block.
        #expect(tall.minX == 0)
        #expect(tall.minY == 0)
        #expect(tall.width == 150)
        #expect(tall.height == PhotoLayout.height(of: frames))
        // Two stacked on the right, sharing that height.
        #expect(upper.minX == 152)
        #expect(lower.minX == 152)
        #expect(upper.width == 150)
        #expect(lower.width == 150)
        #expect(upper.minY == 0)
        #expect(close(upper.maxY + gap, lower.minY))
        #expect(close(lower.maxY, tall.maxY))
        #expect(close(upper.height, lower.height))
        #expect(upper.height < tall.height / 2)
    }

    @Test func fourIsAGrid() {
        let frames = PhotoLayout.frames(count: 4, aspect: 1, width: 302)
        #expect(frames == [
            CGRect(x: 0, y: 0, width: 150, height: 150), CGRect(x: 152, y: 0, width: 150, height: 150),
            CGRect(x: 0, y: 152, width: 150, height: 150), CGRect(x: 152, y: 152, width: 150, height: 150),
        ])
        #expect(PhotoLayout.overflow(count: 4) == 0)
    }

    @Test func sevenShowsFourAndPlusThree() {
        #expect(PhotoLayout.frames(count: 7, aspect: 1, width: 302) == PhotoLayout.frames(count: 4, aspect: 1, width: 302))
        #expect(PhotoLayout.frames(count: 7, aspect: 1, width: 302).count == 4)
        #expect(PhotoLayout.overflow(count: 7) == 3)
        #expect(PhotoLayout.overflow(count: 5) == 1)
        #expect(PhotoLayout.overflow(count: 10) == 6)
        #expect(PhotoLayout.overflow(count: 3) == 0)
        #expect(PhotoLayout.overflow(count: 0) == 0)
    }

    @Test func framesNeverOverlapOrLeaveTheWidth() {
        let aspects: [CGFloat] = [0.05, 0.5, 0.8, 1, 1.91, 10, 0, -2, .nan, .infinity]
        for count in 0...12 {
            for width in [CGFloat(1), 3, 320, 375.5, 1_024] {
                for aspect in aspects {
                    let frames = PhotoLayout.frames(count: count, aspect: aspect, width: width)
                    #expect(frames.count == min(count, PhotoLayout.maxShown))
                    for frame in frames {
                        #expect(frame.width > 0 && frame.height > 0, "count \(count) width \(width) aspect \(aspect)")
                        #expect(frame.minX >= 0 && frame.minY >= 0)
                        #expect(frame.maxX <= width + 0.001, "count \(count) width \(width) aspect \(aspect)")
                        #expect(frame.maxY <= PhotoLayout.height(of: frames) + 0.001)
                        #expect(frame.height <= width * PhotoLayout.tallest + 0.001)
                    }
                    for (index, a) in frames.enumerated() {
                        for b in frames[(index + 1)...] {
                            let shared = a.intersection(b)
                            #expect(shared.isNull || shared.width < 0.001 || shared.height < 0.001,
                                    "count \(count) width \(width): \(a) overlaps \(b)")
                        }
                    }
                }
            }
        }
        #expect(PhotoLayout.frames(count: 3, aspect: 1, width: 0).isEmpty)
        #expect(PhotoLayout.frames(count: 3, aspect: 1, width: -5).isEmpty)
        #expect(PhotoLayout.frames(count: -1, aspect: 1, width: 300).isEmpty)
    }

    // MARK: - Which tier a tile shows

    func tier(_ name: String, _ byte: UInt8) -> MediaTier {
        MediaTier(name: name, hash: Data(repeating: byte, count: 32), size: 10, type: MediaTier.jpeg)
    }

    var thumb: MediaTier { tier("thumb", 1) }
    var screen: MediaTier { tier("screen", 2) }
    var full: MediaTier { tier("full", 3) }
    var photo: MediaItem { MediaItem(w: 4, h: 3, ph: Data([1]), tiers: [thumb, screen, full]) }

    func choose(_ use: PhotoTiers.Use, _ item: MediaItem? = nil, held: [MediaTier] = [], failed: [MediaTier] = [])
        -> PhotoTiers.Choice {
        PhotoTiers.choose(item ?? photo, for: use, held: Set(held.map(\.hash)), failed: Set(failed.map(\.hash)))
    }

    @Test func nothingHeldShowsThePlaceholderAndWaitsForItsTier() {
        #expect(choose(.tile) == PhotoTiers.Choice(show: nil, retry: [], pending: screen.hash))
        #expect(choose(.viewer) == PhotoTiers.Choice(show: nil, retry: [], pending: full.hash))
    }

    @Test func aFeedTileShowsTheBestHeldUpToScreenSize() {
        #expect(choose(.tile, held: [thumb]).show == thumb)
        #expect(choose(.tile, held: [thumb, screen]).show == screen)
        // Full size is held too (I opened it once): the tile still shows the screen size.
        #expect(choose(.tile, held: [thumb, screen, full]).show == screen)
        #expect(choose(.tile, held: [thumb, screen, full]).pending == nil)
        // Only something larger is held: better than a blur.
        #expect(choose(.tile, held: [full]).show == full)
        #expect(choose(.tile, held: [thumb, full]).show == thumb)
    }

    @Test func theViewerShowsTheLargestHeld() {
        #expect(choose(.viewer, held: [thumb]).show == thumb)
        #expect(choose(.viewer, held: [thumb]).pending == full.hash)
        #expect(choose(.viewer, held: [thumb, screen]).show == screen)
        #expect(choose(.viewer, held: [thumb, screen, full]) == PhotoTiers.Choice(show: full, retry: [], pending: nil))
    }

    /// A small photo has fewer tiers: each use settles for the largest one it may show.
    @Test func aPhotoWithFewerTiersUsesTheLargestItHas() {
        let small = MediaItem(w: 4, h: 3, ph: Data([1]), tiers: [thumb])
        #expect(choose(.tile, small).pending == thumb.hash)
        #expect(choose(.viewer, small).pending == thumb.hash)
        #expect(choose(.viewer, small, held: [thumb]) == PhotoTiers.Choice(show: thumb, retry: [], pending: nil))
        let medium = MediaItem(w: 4, h: 3, ph: Data([1]), tiers: [thumb, screen])
        #expect(choose(.viewer, medium, held: [thumb]).pending == screen.hash)
    }

    @Test func aFailedTierWithNothingBetterHeldOffersARetry() {
        // The thumbnail failed and nothing is held: retry it.
        #expect(choose(.tile, failed: [thumb]).retry == [thumb.hash])
        // The screen size failed over a held thumbnail: retry the screen size.
        #expect(choose(.tile, held: [thumb], failed: [screen]).retry == [screen.hash])
        // Both failed: both are retried, smallest first.
        #expect(choose(.tile, failed: [screen, thumb]).retry == [thumb.hash, screen.hash])
        // The thumbnail failed but the screen size is held: nothing to retry.
        #expect(choose(.tile, held: [screen], failed: [thumb]).retry.isEmpty)
        // A failed tier that is held after all (the retry worked): nothing to retry.
        #expect(choose(.tile, held: [thumb, screen], failed: [screen]).retry.isEmpty)
    }

    /// The feed never asks for full size, not even through a retry.
    @Test func aFeedTileNeverRetriesFullSize() {
        #expect(choose(.tile, held: [thumb, screen], failed: [full]).retry.isEmpty)
        #expect(choose(.tile, failed: [full]).retry.isEmpty)
        #expect(choose(.viewer, held: [thumb, screen], failed: [full]).retry == [full.hash])
    }

    @Test func tierNamesIDoNotKnowAreIgnored() {
        let original = tier("original", 9)
        let item = MediaItem(w: 4, h: 3, ph: Data([1]), tiers: [original, thumb])
        #expect(choose(.viewer, item, held: [original]) == PhotoTiers.Choice(show: nil, retry: [], pending: thumb.hash))
        #expect(choose(.viewer, item, held: [original, thumb], failed: [original])
                == PhotoTiers.Choice(show: thumb, retry: [], pending: nil))
        let onlyUnknown = MediaItem(w: 4, h: 3, ph: Data([1]), tiers: [original])
        #expect(choose(.tile, onlyUnknown, held: [original]) == PhotoTiers.Choice(show: nil, retry: [], pending: nil))
    }
}

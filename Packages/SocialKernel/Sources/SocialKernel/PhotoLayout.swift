import Foundation

/// Where a post's photos go in a card of a given width. Pure, so the shapes can be tested without
/// a screen (it lives here, not in SocialUI, because SocialUI has no test target).
///
/// - One photo: its own shape, between a third of the width and 1.25 x the width tall.
/// - Two: side by side, square.
/// - Three: one tall on the left, two stacked on the right.
/// - Four or more: a 2 x 2 grid of the first four; the screen writes "+N" over the fourth.
public enum PhotoLayout {
    /// The gap between photos, in points.
    public static let spacing: CGFloat = 2
    /// The most photos a card shows.
    public static let maxShown = 4
    /// A single photo is at most this many widths tall.
    public static let tallest: CGFloat = 1.25
    /// A single photo is at least this many widths tall (a panorama is not a sliver).
    public static let shortest: CGFloat = 1.0 / 3.0

    /// One frame per photo shown (at most `maxShown`), origin at the block's top left. `aspect` is
    /// the first photo's width over height and only matters when `count` is 1; a shape that is not
    /// a positive, finite number counts as square. Empty when there is nothing to lay out.
    public static func frames(count: Int, aspect: CGFloat, width: CGFloat) -> [CGRect] {
        guard count > 0, width > 0, width.isFinite else { return [] }
        // A gap never eats a tile, however narrow the card.
        let gap = min(spacing, width / 10)
        let half = (width - gap) / 2
        switch count {
        case 1:
            let shape = aspect.isFinite && aspect > 0 ? aspect : 1
            let height = min(max(width / shape, width * shortest), width * tallest)
            return [CGRect(x: 0, y: 0, width: width, height: height)]
        case 2:
            return [
                CGRect(x: 0, y: 0, width: half, height: half),
                CGRect(x: half + gap, y: 0, width: half, height: half),
            ]
        case 3:
            let height = half * 4 / 3
            let small = (height - gap) / 2
            return [
                CGRect(x: 0, y: 0, width: half, height: height),
                CGRect(x: half + gap, y: 0, width: half, height: small),
                CGRect(x: half + gap, y: small + gap, width: half, height: small),
            ]
        default:
            return [
                CGRect(x: 0, y: 0, width: half, height: half),
                CGRect(x: half + gap, y: 0, width: half, height: half),
                CGRect(x: 0, y: half + gap, width: half, height: half),
                CGRect(x: half + gap, y: half + gap, width: half, height: half),
            ]
        }
    }

    /// How many photos are not shown: the N of "+N" over the last tile.
    public static func overflow(count: Int) -> Int {
        max(0, count - maxShown)
    }

    /// The height of the block these frames make.
    public static func height(of frames: [CGRect]) -> CGFloat {
        frames.map(\.maxY).max() ?? 0
    }
}

/// Which of a photo's tiers a screen shows, given what is held.
///
/// A feed tile is content with the screen size; the viewer wants the full size. Each shows the
/// largest tier it holds up to what it wants, over the placeholder. A photo may have fewer tiers
/// (a small picture is never enlarged), and may name tiers this app does not know: those are
/// ignored.
public enum PhotoTiers {
    public enum Use: Equatable, Sendable {
        /// A photo in a card: up to `screen`.
        case tile
        /// The photo viewer: up to `full`.
        case viewer

        var largest: Int {
            switch self {
            case .tile: return 1
            case .viewer: return 2
            }
        }
    }

    /// The tier names this app knows, smallest first.
    public static let names = ["thumb", "screen", "full"]

    public struct Choice: Equatable, Sendable {
        /// The tier to draw; nil for the placeholder alone.
        public var show: MediaTier?
        /// Blobs that failed and would improve on what is shown: a retry mark asks for these.
        /// Smallest first. Never a tier larger than this use wants.
        public var retry: [BlobID]
        /// The tier this use is waiting for (the largest it wants that the photo has), when it is
        /// not held yet: its fetch progress is what a progress ring shows.
        public var pending: BlobID?

        public init(show: MediaTier?, retry: [BlobID], pending: BlobID?) {
            self.show = show
            self.retry = retry
            self.pending = pending
        }
    }

    public static func choose(_ item: MediaItem, for use: Use, held: Set<BlobID>, failed: Set<BlobID>) -> Choice {
        let known: [(rank: Int, tier: MediaTier)] = item.tiers
            .compactMap { tier in names.firstIndex(of: tier.name).map { (rank: $0, tier: tier) } }
            .sorted { $0.rank < $1.rank }
        let wanted = known.filter { $0.rank <= use.largest }
        // The largest held tier this use wants; failing that, the smallest larger one beats a blur.
        let shown = wanted.last { held.contains($0.tier.hash) }
            ?? known.first { $0.rank > use.largest && held.contains($0.tier.hash) }
        let retry = wanted
            .filter { $0.rank > (shown?.rank ?? -1) && failed.contains($0.tier.hash) && !held.contains($0.tier.hash) }
            .map(\.tier.hash)
        let target = wanted.last?.tier
        let pending = target.flatMap { held.contains($0.hash) ? nil : $0.hash }
        return Choice(show: shown?.tier, retry: retry, pending: pending)
    }
}

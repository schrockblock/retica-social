import Foundation
import ComposableArchitecture

/// A blob's name: the SHA-256 of its bytes (32 bytes).
public typealias BlobID = Data

/// One size a photo is encoded at: its name in the post, the most pixels on its longest side, and
/// the most bytes its file may take.
public struct TierSpec: Equatable, Sendable {
    public var name: String
    public var side: Int
    public var maxBytes: Int

    public init(name: String, side: Int, maxBytes: Int) {
        self.name = name
        self.side = side
        self.maxBytes = maxBytes
    }
}

/// Every number that bounds photos. Read through the `\.mediaLimits` dependency so scenarios can
/// shrink them. `standard` holds the values the photos plan fixed ("Global Constraints").
public struct MediaLimits: Equatable, Sendable {
    /// The most photos one post carries.
    public var maxPhotos = 10
    /// Fetched with the post.
    public var thumb = TierSpec(name: "thumb", side: 320, maxBytes: 20_000)
    /// Fetched when the post is on screen.
    public var screen = TierSpec(name: "screen", side: 1_600, maxBytes: 300_000)
    /// Fetched when the photo is opened.
    public var full = TierSpec(name: "full", side: 2_560, maxBytes: 1_000_000)
    /// The most blob transfers this phone serves at once; the rest are answered "busy".
    public var maxServing = 4
    /// The most people asked for a blob besides the peer the post came from and the author.
    public var otherCandidates = 6
    /// In a scope of this many readers or fewer the author is asked first.
    public var authorFirstUpTo = 64
    /// `screen` is also fetched for this many photo posts below the visible ones.
    public var prefetchBelow = 2
    /// The most bytes of other people's blobs kept.
    public var cacheBudgetBytes = 500_000_000
    /// How long the mesh keeps running in the background after I publish a photo post.
    public var postHold: Duration = .seconds(30)
    /// Whether a phone that gets a photo post straight from its author in a large public group
    /// (a seed) also fetches its `screen` size, whether or not anyone looks.
    public var seedFetch = true

    public init() {}

    /// The tiers from smallest to largest.
    public var tiers: [TierSpec] { [thumb, screen, full] }

    public static let standard = MediaLimits()
}

extension MediaLimits: DependencyKey {
    public static let liveValue = MediaLimits.standard
    public static let testValue = MediaLimits.standard
}

extension DependencyValues {
    public var mediaLimits: MediaLimits {
        get { self[MediaLimits.self] }
        set { self[MediaLimits.self] = newValue }
    }
}

/// One encoding of a photo, as the signed post names it. `hash` is the SHA-256 of the file and is
/// its blob id; `size` is the file's byte count, which a receiver uses as the ceiling for a fetch;
/// `type` is the media type ("image/jpeg").
public struct MediaTier: Codable, Equatable, Sendable {
    public var name: String
    public var hash: BlobID
    public var size: Int
    public var type: String

    public init(name: String, hash: BlobID, size: Int, type: String) {
        self.name = name
        self.hash = hash
        self.size = size
        self.type = type
    }

    /// The media type of every tier this app makes.
    public static let jpeg = "image/jpeg"
}

/// One photo in a post: the pixel size of its largest tier, its ThumbHash placeholder, and its
/// tiers. A reader ignores tier names it does not know (`tier(_:)` finds the ones it does), so a
/// later tier breaks nobody.
public struct MediaItem: Codable, Equatable, Sendable {
    public var w: Int
    public var h: Int
    public var ph: Data
    public var tiers: [MediaTier]

    public init(w: Int, h: Int, ph: Data, tiers: [MediaTier]) {
        self.w = w
        self.h = h
        self.ph = ph
        self.tiers = tiers
    }

    /// The tier with this name, nil when the photo has none.
    public func tier(_ name: String) -> MediaTier? {
        tiers.first { $0.name == name }
    }

    public static let sideLimit = 1...20_000
    public static let placeholderBytes = 1...64
    public static let tierCount = 1...8

    /// Width and height in 1...20,000; a placeholder of 1...64 bytes; 1...8 tiers, each with a
    /// 32-byte hash, a size above zero and a name no other tier of the photo has.
    public var isValid: Bool {
        guard Self.sideLimit.contains(w), Self.sideLimit.contains(h),
              Self.placeholderBytes.contains(ph.count),
              Self.tierCount.contains(tiers.count) else { return false }
        var names: Set<String> = []
        for tier in tiers {
            guard tier.hash.count == 32, tier.size > 0, names.insert(tier.name).inserted else { return false }
        }
        return true
    }
}

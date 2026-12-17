import Foundation

/// Body of a `post` record, in the audience's scope.
public struct PostBody: Codable, Equatable, Sendable {
    public var text: String
    /// Always empty: photos are named in `media`. Kept so a text post encodes exactly as it always has.
    public var blobs: [Data]
    /// The post's photos. Left out of the JSON when empty, and empty when the JSON has no `media`
    /// key, so a text post's signed bytes are what they were before photos.
    public var media: [MediaItem]
    /// What makes the post an event. Left out of the JSON when nil, and nil when the JSON has no
    /// `event` key, so an ordinary post's signed bytes are what they were before events.
    public var event: EventDetails?

    public init(text: String, blobs: [Data] = [], media: [MediaItem] = [], event: EventDetails? = nil) {
        self.text = text
        self.blobs = blobs
        self.media = media
        self.event = event
    }

    private enum CodingKeys: String, CodingKey {
        case text, blobs, media, event
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = try container.decode(String.self, forKey: .text)
        blobs = try container.decode([Data].self, forKey: .blobs)
        media = try container.decodeIfPresent([MediaItem].self, forKey: .media) ?? []
        event = try container.decodeIfPresent(EventDetails.self, forKey: .event)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(text, forKey: .text)
        try container.encode(blobs, forKey: .blobs)
        if !media.isEmpty {
            try container.encode(media, forKey: .media)
        }
        if let event {
            try container.encode(event, forKey: .event)
        }
    }

    /// Whether a post with this text, these photos and this event may be published: it has text,
    /// a photo or an event; its text, trimmed, is within `textLimit`, or is empty when there is a
    /// photo or an event; it has at most `limits.maxPhotos` photos; every photo is valid; its
    /// event, if any, is valid (`EventDetails.isValid`).
    public static func isValid(text: String, media: [MediaItem], event: EventDetails? = nil, limits: MediaLimits) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            guard !media.isEmpty || event != nil else { return false }
        } else {
            guard textLimit.contains(trimmed.count) else { return false }
        }
        if let event, !event.isValid { return false }
        return media.count <= limits.maxPhotos && media.allSatisfy(\.isValid)
    }

    /// Post text is 1 to 5,000 characters after trimming.
    public static let textLimit = 1...5_000

    /// The trimmed text, or nil if it is empty or too long.
    public static func validText(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard textLimit.contains(trimmed.count) else { return nil }
        return trimmed
    }
}

/// Body of a `comment` record, in its post's scope.
public struct CommentBody: Codable, Equatable, Sendable {
    public var post: RecordID
    public var text: String

    public init(post: RecordID, text: String) {
        self.post = post
        self.text = text
    }

    /// Comment text is 1 to 1,000 characters after trimming.
    public static let textLimit = 1...1_000

    /// The trimmed text, or nil if it is empty or too long.
    public static func validText(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard textLimit.contains(trimmed.count) else { return nil }
        return trimmed
    }
}

/// Body of a `reaction` record, in its target's scope. The latest per author and target wins; an
/// empty emoji removes the author's reaction.
public struct ReactionBody: Codable, Equatable, Sendable {
    public var target: RecordID
    public var emoji: String

    public init(target: RecordID, emoji: String) {
        self.target = target
        self.emoji = emoji
    }

    /// The reactions the app offers.
    public static let choices = ["👍", "❤️", "😂", "😮", "😢"]
}

extension ReactionBody {
    /// The most UTF-8 bytes a reaction's emoji may take.
    public static let emojiByteLimit = 64

    /// Whether `string` is exactly one emoji a reaction may carry: one `Character` of at most
    /// `emojiByteLimit` bytes whose first scalar is an emoji, and which is shown as one: some scalar
    /// has emoji presentation, or an emoji scalar is followed by VS16 or the keycap mark, or it is
    /// a sequence (flags, families, skin tones). The ASCII emoji scalars (digits, `#`, `*`) count
    /// only as `x VS16`, `x keycap` or `x VS16 keycap`, so a digit with anything else is not one.
    public static func isValidEmoji(_ string: String) -> Bool {
        guard string.count == 1, string.utf8.count <= emojiByteLimit else { return false }
        let scalars = Array(string.unicodeScalars)
        guard let first = scalars.first, first.properties.isEmoji else { return false }
        let vs16: Unicode.Scalar = "\u{FE0F}", keycap: Unicode.Scalar = "\u{20E3}"
        if first.isASCII {
            return scalars == [first, vs16] || scalars == [first, keycap] || scalars == [first, vs16, keycap]
        }
        if scalars.contains(where: { $0.properties.isEmojiPresentation }) { return true }
        for (scalar, next) in zip(scalars, scalars.dropFirst())
        where scalar.properties.isEmoji && (next == vs16 || next == keycap) {
            return true
        }
        return scalars.count > 1
    }

    /// The five, then the other emoji in `reactions` by count (highest first; ties by string).
    /// Emoji with no count are left out.
    public static func bar(_ reactions: [String: Int]) -> [String] {
        let others = reactions
            .filter { $0.value > 0 && !choices.contains($0.key) }
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .map(\.key)
        return choices + others
    }

    /// The three most-used emoji (ties: the five's order first, then by the string) and the total
    /// of all counts.
    public static func summary(_ reactions: [String: Int]) -> (emoji: [String], total: Int) {
        let used = reactions.filter { $0.value > 0 }
        func rank(_ emoji: String) -> Int { choices.firstIndex(of: emoji) ?? choices.count }
        let top = used
            .sorted { a, b in
                if a.value != b.value { return a.value > b.value }
                if rank(a.key) != rank(b.key) { return rank(a.key) < rank(b.key) }
                return a.key < b.key
            }
            .prefix(3)
            .map(\.key)
        return (Array(top), used.values.reduce(0, +))
    }
}

/// Body of a `retract` record, in its target's scope. Only the target's author's retract counts.
public struct RetractBody: Codable, Equatable, Sendable {
    public var target: RecordID

    public init(target: RecordID) {
        self.target = target
    }
}

import Foundation

/// Body of a `post` record, in the audience's scope.
public struct PostBody: Codable, Equatable, Sendable {
    public var text: String
    /// Always empty: photos are named in `media`. Kept so a text post encodes exactly as it always has.
    public var blobs: [Data]
    /// The post's photos. Left out of the JSON when empty, and empty when the JSON has no `media`
    /// key, so a text post's signed bytes are what they were before photos.
    public var media: [MediaItem]

    public init(text: String, blobs: [Data] = [], media: [MediaItem] = []) {
        self.text = text
        self.blobs = blobs
        self.media = media
    }

    private enum CodingKeys: String, CodingKey {
        case text, blobs, media
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = try container.decode(String.self, forKey: .text)
        blobs = try container.decode([Data].self, forKey: .blobs)
        media = try container.decodeIfPresent([MediaItem].self, forKey: .media) ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(text, forKey: .text)
        try container.encode(blobs, forKey: .blobs)
        if !media.isEmpty {
            try container.encode(media, forKey: .media)
        }
    }

    /// Whether a post with this text and these photos may be published: it has text or a photo;
    /// its text, trimmed, is within `textLimit`, or is empty when there is a photo; it has at most
    /// `limits.maxPhotos` photos; every photo is valid.
    public static func isValid(text: String, media: [MediaItem], limits: MediaLimits) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            guard !media.isEmpty else { return false }
        } else {
            guard textLimit.contains(trimmed.count) else { return false }
        }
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

/// Body of a `retract` record, in its target's scope. Only the target's author's retract counts.
public struct RetractBody: Codable, Equatable, Sendable {
    public var target: RecordID

    public init(target: RecordID) {
        self.target = target
    }
}

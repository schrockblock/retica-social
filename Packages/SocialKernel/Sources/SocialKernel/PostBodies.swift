import Foundation

/// Body of a `post` record, in the audience's scope.
public struct PostBody: Codable, Equatable, Sendable {
    public var text: String
    /// Blob ids. Empty until photos land.
    public var blobs: [Data]

    public init(text: String, blobs: [Data] = []) {
        self.text = text
        self.blobs = blobs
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

import Foundation

/// The body of a `profile` record, in the author's public log. The latest one by `issuedAt` wins.
public struct ProfileBody: Codable, Equatable, Sendable {
    public var displayName: String
    public var bio: String
    /// A blob id (photos arrive in a later plan).
    public var avatarBlob: Data?

    public init(displayName: String, bio: String = "", avatarBlob: Data? = nil) {
        self.displayName = displayName
        self.bio = bio
        self.avatarBlob = avatarBlob
    }

    /// Display names are 1 to 40 characters after trimming whitespace and newlines.
    public static let displayNameLimit = 1...40

    /// The trimmed name, or nil if it is empty or longer than 40 characters.
    public static func validDisplayName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard displayNameLimit.contains(trimmed.count) else { return nil }
        return trimmed
    }
}

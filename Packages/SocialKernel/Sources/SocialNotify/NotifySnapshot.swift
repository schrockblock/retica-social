import Foundation

/// What the notification service extension knows about "me" without opening the app's database:
/// who I am, my friends, the people I blocked, display names, the circles I hold, my recent posts
/// and the public keys that verify nudges. The app writes it to the app group whenever any of
/// these change; the extension only reads it. Adapted from Nbhd's `NotifySnapshot`.
///
/// Identities, post ids and circle ids are raw bytes in the arrays (`Data`, base64 in JSON) and
/// lowercase hex in dictionary keys. JSON keys are FROZEN once shipped; bump `currentVersion` on
/// any incompatible change (a snapshot of another version loads as nil, which gives "New activity").
public struct NotifySnapshot: Codable, Equatable, Sendable {
    /// 2: `CircleKind.open`, `CircleInfo.large` and `threads` (public groups). Later optional
    /// fields (`hiddenWords`, `going`) keep 2, since a file without them still loads.
    public static let currentVersion = 2

    /// Mirrors SocialKernel's `CircleKind` raw values (SocialNotify cannot import SocialKernel).
    public enum CircleKind: String, Codable, Sendable, CaseIterable {
        case friends
        case group
        case personal
        /// A public group. Listed only when I take part in it.
        case open
    }

    /// One circle I hold a roster for.
    public struct CircleInfo: Codable, Equatable, Sendable {
        public var name: String
        public var kind: CircleKind
        /// 16-byte identity hashes, owner included: the roster's `members`, or for an `open` circle
        /// its participants. Empty when `large`.
        public var members: [Data]
        /// An `open` circle above SocialKernel's `SpreadLimits.largeAbove` participants (decided by
        /// the app, which can read that limit). Its members are not listed, and only a friend's
        /// post, a comment on my post or on a post in `threads`, give a banner.
        public var large: Bool

        public init(name: String, kind: CircleKind, members: [Data], large: Bool = false) {
            self.name = name
            self.kind = kind
            self.members = large ? [] : members
            self.large = large
        }
    }

    public var version: Int
    /// My 16-byte identity hash.
    public var me: Data
    /// Mutual friends' 16-byte identity hashes (`FriendBook.friends`).
    public var friends: [Data]
    /// Blocked people's 16-byte identity hashes.
    public var blocked: [Data]
    /// Lowercase identity hex to display name (newest profile).
    public var names: [String: String]
    /// Lowercase circle hex to the circle (newest roster, dissolved circles left out).
    public var circles: [String: CircleInfo]
    /// My recent posts' 32-byte record ids, for "commented on your post".
    public var myPosts: [Data]
    /// 32-byte ids of the posts I commented on, newest first, for "commented on a post you
    /// commented on" in large public groups.
    public var threads: [Data]
    /// Lowercase identity hex to the 64-byte public key, so the extension can verify nudges.
    public var keys: [String: Data]
    /// The words I hide (`HiddenWords.entries`); nil when there are none. Optional, so a file
    /// written before it existed still loads.
    public var hiddenWords: [String]?

    /// An event I said I am going to: who hosts it (posted it), so a change from anyone else is
    /// ignored, and its current title.
    public struct GoingInfo: Codable, Equatable, Sendable {
        /// The host's 16-byte identity hash.
        public var host: Data
        public var title: String

        public init(host: Data, title: String) {
            self.host = host
            self.title = title
        }
    }

    /// Lowercase post id hex (32 bytes) to the event, for every event I am going to that is not
    /// over (when the app wrote the file), so "changed" and "cancelled" banners reach only people
    /// going. A cancelled event stays until it is over: the app may take in the cancellation, and
    /// rewrite this file, before the cancellation's push arrives. Nil when there are none.
    /// Optional, so a file written before it existed still loads and `currentVersion` stays 2.
    public var going: [String: GoingInfo]?

    public init(me: Data, friends: [Data] = [], blocked: [Data] = [], names: [String: String] = [:],
                circles: [String: CircleInfo] = [:], myPosts: [Data] = [], threads: [Data] = [],
                keys: [String: Data] = [:], hiddenWords: [String] = [], going: [String: GoingInfo] = [:]) {
        self.version = Self.currentVersion
        self.me = me
        self.friends = friends
        self.blocked = blocked
        self.names = names
        self.circles = circles
        self.myPosts = myPosts
        self.threads = threads
        self.keys = keys
        self.hiddenWords = hiddenWords.isEmpty ? nil : hiddenWords
        self.going = going.isEmpty ? nil : going
    }
}

/// The snapshot file in the app-group container, shared by the app (writer) and the extension
/// (reader). Copied from Nbhd's `NotifySnapshotStore`, with the directory injectable.
public struct NotifySnapshotStore: Sendable {
    public static let fileName = "notify-snapshot.json"

    public let url: URL

    /// `directory/notify-snapshot.json`.
    public init(directory: URL) {
        url = directory.appending(path: Self.fileName)
    }

    /// The store in the `SocialConfig.appGroupID` container; nil when the process lacks the
    /// app-group entitlement.
    public static func appGroup() -> NotifySnapshotStore? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: SocialConfig.appGroupID)
            .map { NotifySnapshotStore(directory: $0) }
    }

    /// Nil when the file is missing, unreadable, corrupt, or written by another snapshot version.
    public func load() -> NotifySnapshot? {
        guard let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(NotifySnapshot.self, from: data),
              snapshot.version == NotifySnapshot.currentVersion
        else { return nil }
        return snapshot
    }

    /// Writes `snapshot` atomically (a temporary file renamed over the old one, so a reader sees the
    /// old file or the new one, never a torn one) unless the file already holds exactly these
    /// bytes. Returns whether it wrote. On iOS the file stays readable after first unlock so the
    /// extension can judge pushes while the phone is locked.
    @discardableResult
    public func save(_ snapshot: NotifySnapshot) throws -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(snapshot)
        if let existing = try? Data(contentsOf: url), existing == data { return false }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: [.atomic])
        #endif
        return true
    }
}

import Foundation

/// What a circle is for. Fixed by the circle's first roster.
public enum CircleKind: String, Codable, Sendable, CaseIterable {
    /// One per person, kept equal to their mutual friends. Only the owner posts.
    case friends
    /// Every member posts; the owner (admin) changes the roster.
    case group
    /// A hand-picked subset (later plan). Only the owner posts.
    case personal
}

/// A `roster` record's body: the circle's whole membership at one revision. Its scope is
/// `.circle(circle)`. An empty `members` dissolves the circle.
public struct RosterBody: Codable, Equatable, Sendable {
    public var circle: CircleID
    public var kind: CircleKind
    public var name: String
    /// Owner included; at most `CircleBook.maxMembers`.
    public var members: [IdentityHash]
    public var revision: UInt64
    /// For `group` and `personal` circles, the nonce the id was derived from
    /// (`CircleID.derived(owner:nonce:)`), so anyone can check the author owns the id. nil for a
    /// `friends` circle, whose id is `FriendsCircle.id(of: owner)`. Omitted from the JSON when nil.
    public var nonce: CircleNonce?

    public init(circle: CircleID, kind: CircleKind, name: String, members: [IdentityHash], revision: UInt64,
                nonce: CircleNonce? = nil) {
        self.circle = circle
        self.kind = kind
        self.name = name
        self.members = members
        self.revision = revision
        self.nonce = nonce
    }
}

/// A `leave` record's body: a member leaves `circle`. The owner answers with a new roster.
public struct LeaveBody: Codable, Equatable, Sendable {
    public var circle: CircleID

    public init(circle: CircleID) {
        self.circle = circle
    }
}

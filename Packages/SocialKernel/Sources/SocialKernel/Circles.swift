import Foundation
import CryptoKit

/// The 16 random bytes a group or personal circle's id is derived from. Carried in every roster of
/// that circle (`RosterBody.nonce`) so any reader can check the roster's author owns the id.
public struct CircleNonce: FixedLengthHash {
    public static let length = 16
    public let bytes: Data
    public init(unchecked bytes: Data) {
        precondition(bytes.count == Self.length, "CircleNonce needs \(Self.length) bytes")
        self.bytes = Data(bytes)
    }

    public static func random() -> CircleNonce {
        var generator = SystemRandomNumberGenerator()
        return CircleNonce(unchecked: Data((0..<length).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
    }
}

extension CircleID {
    /// A group or personal circle's id: the first 16 bytes of `SHA256("circle" ‖ owner ‖ nonce)`.
    /// Only `owner` can sign a roster that matches it, so a forged first roster cannot capture it.
    public static func derived(owner: IdentityHash, nonce: CircleNonce) -> CircleID {
        var data = Data("circle".utf8)
        data.append(owner.bytes)
        data.append(nonce.bytes)
        return CircleID(unchecked: Data(SHA256.hash(data: data).prefix(length)))
    }

    /// A fresh id for a new group or personal circle owned by `owner`, with the nonce its rosters
    /// must carry.
    public static func mint(owner: IdentityHash) -> (id: CircleID, nonce: CircleNonce) {
        let nonce = CircleNonce.random()
        return (derived(owner: owner, nonce: nonce), nonce)
    }
}

extension RosterBody {
    /// Whether `author` owns `circle` by the rule for its kind:
    /// - `friends`: `circle == FriendsCircle.id(of: author)` and no nonce;
    /// - `group`, `personal`: `circle == CircleID.derived(owner: author, nonce: nonce)`.
    public func idBelongs(to author: IdentityHash) -> Bool {
        switch kind {
        case .friends:
            return nonce == nil && circle == FriendsCircle.id(of: author)
        case .group, .personal:
            guard let nonce else { return false }
            return circle == CircleID.derived(owner: author, nonce: nonce)
        }
    }
}

/// A circle as the newest applicable roster describes it.
public struct Circle: Equatable, Sendable, Identifiable {
    public var id: CircleID
    public var kind: CircleKind
    /// The circle's owner: the author of its rosters, checkable from the id
    /// (`RosterBody.idBelongs(to:)`). Never changes.
    public var owner: IdentityHash
    public var name: String
    /// Owner included. Empty once dissolved.
    public var members: Set<IdentityHash>
    public var revision: UInt64
    /// True once the owner publishes an empty roster. Final: later rosters are ignored.
    public var dissolved: Bool
    /// The nonce the id was derived from (group and personal circles; nil for Friends). The owner
    /// copies it into every later roster.
    public var nonce: CircleNonce?

    public init(id: CircleID, kind: CircleKind, owner: IdentityHash, name: String,
                members: Set<IdentityHash>, revision: UInt64, dissolved: Bool = false,
                nonce: CircleNonce? = nil) {
        self.id = id
        self.kind = kind
        self.owner = owner
        self.name = name
        self.members = members
        self.revision = revision
        self.dissolved = dissolved
        self.nonce = nonce
    }
}

/// Every circle I know of, folded from `roster` records. Pure: the same rosters in the same order
/// always give the same book.
///
/// The rule (ReTiCAMsgr's `GroupRoster.applies`, plus an owner check from the id): a roster applies
/// only if its circle id belongs to its author (`RosterBody.idBelongs(to:)`), so even the first
/// roster seen for an id must come from the owner. The first roster fixes the kind; after that a
/// roster applies only if the owner signed it with a strictly higher revision, and never once the
/// circle is dissolved.
public struct CircleBook: Equatable, Sendable {
    /// The circle size cap.
    public static let maxMembers = 64

    public private(set) var circles: [CircleID: Circle]

    public init(circles: [CircleID: Circle] = [:]) {
        self.circles = circles
    }

    /// Applies `roster` if the rule allows it. Returns true if it changed anything.
    @discardableResult
    public mutating func apply(_ roster: SignedRecord<RosterBody>) -> Bool {
        let body = roster.body
        guard roster.kind == .roster, roster.scope == .circle(body.circle),
              body.idBelongs(to: roster.author), roster.verify()
        else { return false }
        var members = Set(body.members)
        guard members.count == body.members.count, members.count <= Self.maxMembers else { return false }
        let dissolves = members.isEmpty
        if !dissolves { members.insert(roster.author) }
        guard members.count <= Self.maxMembers else { return false }

        if let current = circles[body.circle] {
            guard !current.dissolved,
                  roster.author == current.owner,
                  body.kind == current.kind,
                  body.revision > current.revision
            else { return false }
        }
        let owner = circles[body.circle]?.owner ?? roster.author
        circles[body.circle] = Circle(
            id: body.circle, kind: body.kind, owner: owner, name: body.name,
            members: members, revision: body.revision, dissolved: dissolves, nonce: body.nonce)
        return true
    }

    /// Circles (not dissolved) that list `identity`, by id.
    public func circles(containing identity: IdentityHash) -> [Circle] {
        circles.values
            .filter { !$0.dissolved && $0.members.contains(identity) }
            .sorted { $0.id < $1.id }
    }

    /// `owner`'s Friends circle, if I hold its roster.
    public func friendsCircle(of owner: IdentityHash) -> Circle? {
        circles.values
            .filter { $0.kind == .friends && $0.owner == owner && !$0.dissolved }
            .min { $0.id < $1.id }
    }

    /// The book folded from `rosters` in `issuedAt` order (ties by id), so a rebuild does not
    /// depend on the order a store returns them in.
    public static func rebuild(from rosters: [SignedRecord<RosterBody>]) -> CircleBook {
        var book = CircleBook()
        for roster in rosters.sorted(by: { ($0.issuedAt, $0.id) < ($1.issuedAt, $1.id) }) {
            book.apply(roster)
        }
        return book
    }
}

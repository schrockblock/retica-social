import Foundation

/// Who is in one `open` circle, folded from self-signed `join` and `leave` records and from
/// moderators' `ban` records. Pure and order-independent: the same records give the same
/// membership whatever order they arrive in.
///
/// - A person's newest own `join` or `leave`, by `(issuedAt, id)`, decides whether they joined.
/// - A `ban` counts only while its author is a moderator and its target is not the owner. Among
///   the counting bans of one target the newest by `(issuedAt, id)` decides; `lifted` clears it.
/// - Every ban is remembered, counting or not, so a charter that later names its author a
///   moderator (or demotes them) changes the outcome (`setModerators`).
///
/// The owner is not added here; `CircleBook.participants(of:)` adds them.
public struct OpenMembership: Equatable, Sendable {
    /// The newest membership record or ban seen for one person.
    struct Stamp: Equatable, Sendable, Comparable {
        var issuedAt: UInt64
        var id: RecordID

        static func < (lhs: Stamp, rhs: Stamp) -> Bool {
            (lhs.issuedAt, lhs.id) < (rhs.issuedAt, rhs.id)
        }
    }

    struct MembershipMark: Equatable, Sendable {
        var stamp: Stamp
        var joined: Bool
    }

    struct BanMark: Equatable, Sendable {
        var stamp: Stamp
        var author: IdentityHash
        var lifted: Bool
    }

    public let circle: CircleID
    public let owner: IdentityHash
    /// Joined (newest own record is a `join`) and not banned. The owner only if they joined.
    public private(set) var participants: Set<IdentityHash> = []
    /// Targets whose newest counting ban is not lifted.
    public private(set) var banned: Set<IdentityHash> = []
    /// The moderator list the bans were last evaluated against.
    public private(set) var moderators: Set<IdentityHash>

    private var membership: [IdentityHash: MembershipMark] = [:]
    /// Every ban seen, by target and record id.
    private var bans: [IdentityHash: [RecordID: BanMark]] = [:]

    public init(circle: CircleID, owner: IdentityHash, moderators: Set<IdentityHash> = []) {
        self.circle = circle
        self.owner = owner
        self.moderators = moderators
    }

    /// Everyone whose newest own record is a `join`, banned or not.
    public var joined: Set<IdentityHash> {
        Set(membership.compactMap { $0.value.joined ? $0.key : nil })
    }

    /// Applies a `join`, `leave` or `ban` record of this circle, evaluating bans against
    /// `moderators`. Records of other kinds or circles, and bodies that do not decode, are
    /// ignored. Returns true if `participants` or `banned` changed.
    @discardableResult
    public mutating func apply(_ record: RecordEnvelope, moderators: Set<IdentityHash>) -> Bool {
        var changed = setModerators(moderators)
        guard record.scope == .circle(circle) else { return changed }
        let stamp = Stamp(issuedAt: record.issuedAt, id: record.id)
        switch record.kind {
        case .join:
            if let body = record.decode(JoinBody.self)?.body, body.circle == circle {
                note(record.author, MembershipMark(stamp: stamp, joined: true))
                changed = refresh(record.author) || changed
            }
        case .leave:
            if let body = record.decode(LeaveBody.self)?.body, body.circle == circle {
                note(record.author, MembershipMark(stamp: stamp, joined: false))
                changed = refresh(record.author) || changed
            }
        case .ban:
            if let body = record.decode(BanBody.self)?.body, body.circle == circle {
                bans[body.member, default: [:]][record.id] =
                    BanMark(stamp: stamp, author: record.author, lifted: body.lifted)
                changed = refresh(body.member) || changed
            }
        default:
            break
        }
        return changed
    }

    /// Re-evaluates every remembered ban against a new moderator list (a new charter revision).
    /// Returns true if `participants` or `banned` changed.
    @discardableResult
    public mutating func setModerators(_ moderators: Set<IdentityHash>) -> Bool {
        guard moderators != self.moderators else { return false }
        self.moderators = moderators
        var changed = false
        for target in bans.keys {
            changed = refresh(target) || changed
        }
        return changed
    }

    private mutating func note(_ person: IdentityHash, _ mark: MembershipMark) {
        if let current = membership[person], !(current.stamp < mark.stamp) { return }
        membership[person] = mark
    }

    /// Whether `person`'s newest counting ban stands.
    private func isBannedNow(_ person: IdentityHash) -> Bool {
        guard person != owner, let marks = bans[person] else { return false }
        let newest = marks.values
            .filter { moderators.contains($0.author) }
            .max { $0.stamp < $1.stamp }
        return newest.map { !$0.lifted } ?? false
    }

    /// Recomputes `person`'s place in `banned` and `participants`. Returns true if either changed.
    private mutating func refresh(_ person: IdentityHash) -> Bool {
        let isBanned = isBannedNow(person)
        let isIn = membership[person]?.joined == true && !isBanned
        let bannedChanged = isBanned ? banned.insert(person).inserted : banned.remove(person) != nil
        let inChanged = isIn ? participants.insert(person).inserted : participants.remove(person) != nil
        return bannedChanged || inChanged
    }
}

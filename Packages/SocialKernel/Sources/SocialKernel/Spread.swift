import Foundation
import CommonCrypto
import ComposableArchitecture

/// Every number that bounds how a record spreads through a large circle. Read through the
/// `\.spreadLimits` dependency so scenarios can shrink them. `standard` holds the values the
/// public-groups plan fixed ("Global Constraints"); `docs/testing/spread-limits.md` holds what the
/// simulation measured with them.
public struct SpreadLimits: Equatable, Sendable {
    /// A circle is large above this many participants. At or below it, everyone is sent everything.
    public var largeAbove = 64
    /// The most packets an author sends for a content or governance record in a large circle.
    public var maxSeeds = 32
    /// The most packets an author sends for a `join` or `leave` in a large circle.
    public var membershipSeeds = 8
    /// How many a first-time receiver forwards a content record to, below `forwardMediumFrom`
    /// known members.
    public var forwardSmall = 3
    /// From this many known members, content records are forwarded to `forwardMedium`.
    public var forwardMediumFrom = 300
    public var forwardMedium = 2
    /// Above this many known members, content records are forwarded to `forwardLarge`.
    public var forwardLargeAbove = 1_000
    public var forwardLarge = 1
    /// How many a first-time receiver forwards a charter (`roster`) or `ban` to, at any size.
    public var governanceForward = 3
    /// Only records issued this recently are forwarded.
    public var forwardMaxAgeMilliseconds: UInt64 = 24 * 60 * 60 * 1000
    /// The most records of one author a phone forwards per hour in one circle.
    public var forwardsPerAuthorPerHour = 20
    /// A scope holding more ids than this in the catch-up window is reconciled by day digests.
    public var digestAbove = 256
    /// `join` records per member page.
    public var memberPage = 500
    /// How often an open app reconciles each large circle.
    public var reconcileInterval: Duration = .seconds(300)
    /// How many reachable participants each reconcile pulls from.
    public var reconcilePeers = 3

    public init() {}

    /// How many members a first-time receiver forwards a content record to: `forwardSmall` (3)
    /// below `forwardMediumFrom` (300) known members, `forwardMedium` (2) from there up to
    /// `forwardLargeAbove` (1,000), `forwardLarge` (1) above.
    public func forward(knownMembers: Int) -> Int {
        if knownMembers > forwardLargeAbove { return forwardLarge }
        if knownMembers >= forwardMediumFrom { return forwardMedium }
        return forwardSmall
    }

    public static let standard = SpreadLimits()
}

extension SpreadLimits: DependencyKey {
    public static let liveValue = SpreadLimits.standard
    public static let testValue = SpreadLimits.standard
}

extension DependencyValues {
    public var spreadLimits: SpreadLimits {
        get { self[SpreadLimits.self] }
        set { self[SpreadLimits.self] = newValue }
    }
}

/// Who a record goes to in a circle, and who a first-time receiver passes it on to. Pure: the
/// same inputs always give the same people in the same order.
///
/// At or below `SpreadLimits.largeAbove` participants a circle behaves as before: every
/// participant is a seed and nobody forwards. Above it an author sends to a bounded set of seeds
/// (the people the record is for first, then members ordered by a hash of the record), and a
/// first-time receiver forwards to a few more, ordered by a hash that includes the receiver so
/// different forwarders pick different people.
public enum Spread {
    public enum Class: Equatable, Sendable {
        /// Posts, comments, reactions, retracts and everything else.
        case content
        /// `roster` (the charter) and `ban`: always forwarded to `governanceForward`.
        case governance
        /// `join` and `leave`: few seeds, never forwarded.
        case membership
    }

    public static func classify(_ kind: RecordKind) -> Class {
        switch kind {
        case .roster, .ban: .governance
        case .join, .leave: .membership
        default: .content
        }
    }

    /// `participants > largeAbove`.
    public static func isLarge(_ participants: Int, limits: SpreadLimits) -> Bool {
        participants > limits.largeAbove
    }

    /// The members the author sends `record` to, never `me`.
    ///
    /// Not large: every other participant, in ascending id order. Large: the `interested` people
    /// who are participants, in the given order, cut to the cap (`maxSeeds`, or `membershipSeeds`
    /// for a `join` or `leave`); then the remaining participants in ascending
    /// `SHA256(record ‖ member)` until the cap.
    public static func seeds(record: RecordID, kind: RecordKind, participants: Set<IdentityHash>,
                             interested: [IdentityHash], me: IdentityHash,
                             limits: SpreadLimits) -> [IdentityHash] {
        guard isLarge(participants.count, limits: limits) else {
            return participants.filter { $0 != me }.sorted()
        }
        let cap = classify(kind) == .membership ? limits.membershipSeeds : limits.maxSeeds
        var chosen: [IdentityHash] = []
        var taken: Set<IdentityHash> = [me]
        for person in interested where chosen.count < cap && participants.contains(person) && !taken.contains(person) {
            chosen.append(person)
            taken.insert(person)
        }
        guard chosen.count < cap else { return chosen }
        chosen += lowest(cap - chosen.count, of: participants, skipping: taken, prefix: [record.bytes])
        return chosen
    }

    /// The members a first-time receiver `me` forwards `record` to.
    ///
    /// Not large, or a `join` or `leave`: none. Otherwise the first `n` participants not in
    /// `excluding` and not `me`, in ascending `SHA256(record ‖ me ‖ member)`, with
    /// `n = governanceForward` for a charter or `ban` and `forward(knownMembers: participants.count)`
    /// for everything else.
    public static func forwardTargets(record: RecordID, kind: RecordKind, participants: Set<IdentityHash>,
                                      me: IdentityHash, excluding: Set<IdentityHash>,
                                      limits: SpreadLimits) -> [IdentityHash] {
        guard isLarge(participants.count, limits: limits) else { return [] }
        let n: Int
        switch classify(kind) {
        case .membership: return []
        case .governance: n = limits.governanceForward
        case .content: n = limits.forward(knownMembers: participants.count)
        }
        return lowest(n, of: participants, skipping: excluding.union([me]), prefix: [record.bytes, me.bytes])
    }

    /// The `count` members of `pool` not in `skipping` with the lowest `SHA256(prefix ‖ member)`,
    /// ascending. Members are compared by the digest's first 8 bytes, then by id: the same order
    /// as the whole digest unless two 64-bit prefixes collide.
    static func lowest(_ count: Int, of pool: Set<IdentityHash>, skipping: Set<IdentityHash>,
                       prefix: [Data]) -> [IdentityHash] {
        guard count > 0 else { return [] }
        // One buffer `prefix ‖ member`, hashed in one call per member (CommonCrypto's one-shot
        // SHA-256 is the same function as CryptoKit's and several times faster here).
        let head = prefix.reduce(into: Data()) { $0.append($1) }
        let tail = head.count
        let message = UnsafeMutableRawBufferPointer.allocate(byteCount: tail + IdentityHash.length, alignment: 8)
        let digest = UnsafeMutableRawBufferPointer.allocate(byteCount: Int(CC_SHA256_DIGEST_LENGTH), alignment: 8)
        defer {
            message.deallocate()
            digest.deallocate()
        }
        head.copyBytes(to: message)
        let memberSlot = UnsafeMutableRawBufferPointer(rebasing: message[tail...])
        // Sorted ascending, at most `count` long.
        var best: [(key: UInt64, member: IdentityHash)] = []
        best.reserveCapacity(count + 1)
        for member in pool {
            member.bytes.copyBytes(to: memberSlot)
            CC_SHA256(message.baseAddress, CC_LONG(message.count), digest.baseAddress?.assumingMemoryBound(to: UInt8.self))
            let key = digest.loadUnaligned(as: UInt64.self).bigEndian
            if best.count == count, let last = best.last, (last.key, last.member) < (key, member) { continue }
            // `skipping` is small; check it only for a member that would be kept.
            if skipping.contains(member) { continue }
            var low = 0, high = best.count
            while low < high {
                let mid = (low + high) / 2
                if (best[mid].key, best[mid].member) < (key, member) { low = mid + 1 } else { high = mid }
            }
            best.insert((key, member), at: low)
            if best.count > count { best.removeLast() }
        }
        return best.map(\.member)
    }
}

import Foundation
import Testing
@testable import SocialKernel

/// An `open` circle owned by `owner`, with `moderator` named in the first charter, and helpers to
/// sign its membership records.
struct OpenGroup {
    let owner = Signer.ephemeral()
    let moderator = Signer.ephemeral()
    let alice = Signer.ephemeral()
    let bob = Signer.ephemeral()
    let id: CircleID
    let nonce: CircleNonce

    init() {
        (id, nonce) = CircleID.mint(owner: owner.identity)
    }

    func charter(_ moderators: [Signer], revision: UInt64, issuedAt: UInt64? = nil,
                 name: String = "Hill Street Walkers") throws -> SignedRecord<RosterBody> {
        try owner.sign(RosterBody(circle: id, kind: .open, name: name, members: moderators.map(\.identity),
                                  revision: revision, nonce: nonce),
                       kind: .roster, scope: .circle(id), issuedAt: issuedAt ?? revision)
    }

    func join(_ signer: Signer, at issuedAt: UInt64, circle: CircleID? = nil) throws -> RecordEnvelope {
        try #require(RecordEnvelope(try signer.sign(JoinBody(circle: circle ?? id), kind: .join, scope: .circle(id),
                                                   issuedAt: issuedAt)))
    }

    func leave(_ signer: Signer, at issuedAt: UInt64) throws -> RecordEnvelope {
        try #require(RecordEnvelope(try signer.sign(LeaveBody(circle: id), kind: .leave, scope: .circle(id),
                                                   issuedAt: issuedAt)))
    }

    func ban(_ target: IdentityHash, by signer: Signer, at issuedAt: UInt64, lifted: Bool = false) throws -> RecordEnvelope {
        try #require(RecordEnvelope(try signer.sign(BanBody(circle: id, member: target, lifted: lifted), kind: .ban,
                                                   scope: .circle(id), issuedAt: issuedAt)))
    }

    /// A book holding the first charter (owner and `moderator`).
    func book() throws -> CircleBook {
        var book = CircleBook()
        let applied = book.apply(try charter([owner, moderator], revision: 1))
        #expect(applied)
        return book
    }
}

@Suite struct OpenMembershipTests {
    let g = OpenGroup()

    @Test func joinThenLeaveIsOut() throws {
        var book = try g.book()
        do { let changed = book.applyMembership(try g.join(g.alice, at: 10)); #expect(changed) }
        #expect(book.participants(of: g.id).contains(g.alice.identity))
        do { let changed = book.applyMembership(try g.leave(g.alice, at: 11)); #expect(changed) }
        #expect(!book.participants(of: g.id).contains(g.alice.identity))
    }

    @Test func leaveThenJoinIsIn() throws {
        var book = try g.book()
        // Applied out of order: the newer join wins over the older leave either way.
        book.applyMembership(try g.join(g.alice, at: 12))
        book.applyMembership(try g.leave(g.alice, at: 11))
        #expect(book.participants(of: g.id).contains(g.alice.identity))
    }

    @Test func equalTimestampsBreakByRecordID() throws {
        let join = try g.join(g.alice, at: 10)
        let leave = try g.leave(g.alice, at: 10)
        let joinWins = join.id > leave.id
        for order in [[join, leave], [leave, join]] {
            var book = try g.book()
            for record in order { book.applyMembership(record) }
            #expect(book.participants(of: g.id).contains(g.alice.identity) == joinWins)
        }
    }

    @Test func moderatorBanRemoves() throws {
        var book = try g.book()
        book.applyMembership(try g.join(g.alice, at: 10))
        do { let changed = book.applyMembership(try g.ban(g.alice.identity, by: g.moderator, at: 11)); #expect(changed) }
        #expect(!book.participants(of: g.id).contains(g.alice.identity))
        #expect(book.isBanned(g.alice.identity, in: g.id))
    }

    @Test func liftedBanRestores() throws {
        var book = try g.book()
        book.applyMembership(try g.join(g.alice, at: 10))
        book.applyMembership(try g.ban(g.alice.identity, by: g.moderator, at: 11))
        do { let changed = book.applyMembership(try g.ban(g.alice.identity, by: g.owner, at: 12, lifted: true)); #expect(changed) }
        #expect(book.participants(of: g.id).contains(g.alice.identity))
        #expect(!book.isBanned(g.alice.identity, in: g.id))
    }

    @Test func aFreshJoinAfterABanStaysOut() throws {
        var book = try g.book()
        book.applyMembership(try g.join(g.alice, at: 10))
        book.applyMembership(try g.ban(g.alice.identity, by: g.moderator, at: 11))
        book.applyMembership(try g.leave(g.alice, at: 12))
        book.applyMembership(try g.join(g.alice, at: 13))
        #expect(!book.participants(of: g.id).contains(g.alice.identity))
        #expect(book.isBanned(g.alice.identity, in: g.id))
    }

    @Test func banByANonModeratorIsIgnored() throws {
        var book = try g.book()
        book.applyMembership(try g.join(g.alice, at: 10))
        book.applyMembership(try g.join(g.bob, at: 10))
        do { let changed = book.applyMembership(try g.ban(g.alice.identity, by: g.bob, at: 11)); #expect(!changed) }
        #expect(book.participants(of: g.id).contains(g.alice.identity))
        #expect(!book.isBanned(g.alice.identity, in: g.id))
    }

    @Test func banBeforeItsAuthorBecomesModeratorAppliesAfter() throws {
        var book = try g.book()
        book.applyMembership(try g.join(g.alice, at: 10))
        book.applyMembership(try g.ban(g.alice.identity, by: g.bob, at: 11))
        #expect(book.participants(of: g.id).contains(g.alice.identity))
        // The charter naming bob arrives after his ban.
        do { let changed = book.apply(try g.charter([g.owner, g.moderator, g.bob], revision: 2, issuedAt: 20)); #expect(changed) }
        #expect(!book.participants(of: g.id).contains(g.alice.identity))
        #expect(book.isBanned(g.alice.identity, in: g.id))
    }

    @Test func banAfterItsAuthorIsDemotedStopsCounting() throws {
        var book = try g.book()
        book.applyMembership(try g.join(g.alice, at: 10))
        book.applyMembership(try g.ban(g.alice.identity, by: g.moderator, at: 11))
        #expect(book.isBanned(g.alice.identity, in: g.id))
        book.apply(try g.charter([g.owner], revision: 2, issuedAt: 20))
        #expect(!book.isBanned(g.alice.identity, in: g.id))
        #expect(book.participants(of: g.id).contains(g.alice.identity))
    }

    @Test func theOwnerCannotBeBanned() throws {
        var book = try g.book()
        do { let changed = book.applyMembership(try g.ban(g.owner.identity, by: g.moderator, at: 11)); #expect(!changed) }
        #expect(!book.isBanned(g.owner.identity, in: g.id))
        #expect(book.participants(of: g.id).contains(g.owner.identity))
    }

    @Test func theOwnerIsAParticipantWithoutJoining() throws {
        let book = try g.book()
        #expect(book.participants(of: g.id) == [g.owner.identity])
        // A moderator is not a participant until they join.
        #expect(!book.participants(of: g.id).contains(g.moderator.identity))
        #expect(book.circles(containing: g.owner.identity).map(\.id) == [g.id])
    }

    @Test func aJoinNamingAnotherCircleIsIgnored() throws {
        var book = try g.book()
        do { let changed = book.applyMembership(try g.join(g.alice, at: 10, circle: CircleID.random())); #expect(!changed) }
        #expect(!book.participants(of: g.id).contains(g.alice.identity))
    }

    @Test func circlesContainingFollowsParticipants() throws {
        var book = try g.book()
        #expect(book.circles(containing: g.alice.identity).isEmpty)
        book.applyMembership(try g.join(g.alice, at: 10))
        #expect(book.circles(containing: g.alice.identity).map(\.id) == [g.id])
        book.applyMembership(try g.ban(g.alice.identity, by: g.owner, at: 11))
        #expect(book.circles(containing: g.alice.identity).isEmpty)
    }

    @Test func rebuildGivesTheSameBookInAnyOrder() throws {
        let charters = [
            try g.charter([g.owner], revision: 1, issuedAt: 1),
            try g.charter([g.owner, g.bob], revision: 2, issuedAt: 30),
            try g.charter([g.owner, g.moderator], revision: 3, issuedAt: 40),
        ]
        let carol = Signer.ephemeral()
        let membership = [
            try g.join(g.alice, at: 10), try g.join(g.bob, at: 10), try g.join(carol, at: 10),
            try g.leave(carol, at: 12), try g.join(carol, at: 14),
            // bob bans alice while he is a moderator (rev 2) and is later demoted (rev 3).
            try g.ban(g.alice.identity, by: g.bob, at: 31),
            // the moderator of rev 3 bans carol, then the owner lifts it, then bans her again.
            try g.ban(carol.identity, by: g.moderator, at: 41),
            try g.ban(carol.identity, by: g.owner, at: 42, lifted: true),
            try g.ban(carol.identity, by: g.moderator, at: 43),
        ]
        let reference = CircleBook.rebuild(from: charters, membership: membership)
        #expect(reference.participants(of: g.id) == [g.owner.identity, g.alice.identity, g.bob.identity])
        #expect(reference.isBanned(carol.identity, in: g.id))
        #expect(!reference.isBanned(g.alice.identity, in: g.id))

        var rng = SeededGenerator(seed: 20261203)
        for _ in 0..<3 {
            let shuffled = CircleBook.rebuild(from: charters.shuffled(using: &rng),
                                              membership: membership.shuffled(using: &rng))
            #expect(shuffled == reference)
        }

        // Applied one by one as a phone would see them, rosters interleaved, the outcome is the same.
        var live = CircleBook()
        live.apply(charters[0])
        for record in membership.prefix(5) { live.applyMembership(record) }
        live.apply(charters[1])
        for record in membership.dropFirst(5) { live.applyMembership(record) }
        live.apply(charters[2])
        #expect(live.participants(of: g.id) == reference.participants(of: g.id))
        #expect(live.open[g.id]?.banned == reference.open[g.id]?.banned)
    }
}

/// A small deterministic generator (SplitMix64) for shuffles and simulations.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

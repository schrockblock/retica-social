import Foundation
import Testing
@testable import SocialKernel

private func roster(_ signer: Signer, _ circle: CircleID, kind: CircleKind = .group, name: String = "Hill Street",
                    members: [IdentityHash], revision: UInt64, nonce: CircleNonce?,
                    issuedAt: UInt64 = 1) throws -> SignedRecord<RosterBody> {
    try signer.sign(RosterBody(circle: circle, kind: kind, name: name, members: members, revision: revision, nonce: nonce),
                    kind: .roster, scope: .circle(circle), issuedAt: issuedAt)
}

private func people(_ n: Int) -> [IdentityHash] {
    (0..<n).map { i in IdentityHash(unchecked: Data([UInt8(i / 256), UInt8(i % 256)] + Array(repeating: 0xEE, count: 14))) }
}

@Suite struct CirclesTests {
    let owner = Signer.ephemeral()
    let member = Signer.ephemeral()
    let stranger = Signer.ephemeral()
    let nonce: CircleNonce
    let circle: CircleID

    init() {
        (circle, nonce) = CircleID.mint(owner: owner.identity)
    }

    /// A roster of the owner's group `circle`.
    private func ownerRoster(name: String = "Hill Street", members: [IdentityHash], revision: UInt64,
                             issuedAt: UInt64 = 1) throws -> SignedRecord<RosterBody> {
        try roster(owner, circle, name: name, members: members, revision: revision, nonce: nonce, issuedAt: issuedAt)
    }

    @Test func firstRosterFromTheOwnerCreatesTheCircle() throws {
        var book = CircleBook()
        do { let changed = book.apply(try ownerRoster(members: [owner.identity, member.identity], revision: 1)); #expect(changed) }
        let c = try #require(book.circles[circle])
        #expect(c.owner == owner.identity)
        #expect(c.members == [owner.identity, member.identity])
        #expect(c.kind == .group)
        #expect(c.revision == 1)
        #expect(!c.dissolved)
        #expect(c.nonce == nonce)
    }

    @Test func ownerIsAlwaysAMember() throws {
        var book = CircleBook()
        book.apply(try ownerRoster(members: [member.identity], revision: 1))
        #expect(book.circles[circle]?.members == [owner.identity, member.identity])
    }

    @Test func higherRevisionFromTheOwnerApplies() throws {
        var book = CircleBook()
        book.apply(try ownerRoster(members: [owner.identity, member.identity], revision: 1))
        do { let changed = book.apply(try ownerRoster(name: "Renamed", members: [owner.identity], revision: 2)); #expect(changed) }
        #expect(book.circles[circle]?.members == [owner.identity])
        #expect(book.circles[circle]?.name == "Renamed")
        #expect(book.circles[circle]?.revision == 2)
    }

    @Test(arguments: [UInt64(5), 4])
    func equalOrLowerRevisionIsIgnored(revision: UInt64) throws {
        var book = CircleBook()
        book.apply(try ownerRoster(members: [owner.identity, member.identity], revision: 5))
        do { let changed = book.apply(try ownerRoster(members: [owner.identity], revision: revision)); #expect(!changed) }
        #expect(book.circles[circle]?.members == [owner.identity, member.identity])
        #expect(book.circles[circle]?.revision == 5)
    }

    @Test func higherRevisionFromANonOwnerIsIgnored() throws {
        var book = CircleBook()
        book.apply(try ownerRoster(members: [owner.identity, member.identity], revision: 1))
        do { let changed = book.apply(try roster(member, circle, members: [member.identity, stranger.identity], revision: 9, nonce: nonce)); #expect(!changed) }
        #expect(book.circles[circle]?.owner == owner.identity)
        #expect(book.circles[circle]?.members == [owner.identity, member.identity])
    }

    @Test func sixtyFourMembersApplySixtyFiveAreRejected() throws {
        var book = CircleBook()
        let sixtyThree = people(63)
        do { let changed = book.apply(try ownerRoster(members: [owner.identity] + sixtyThree, revision: 1)); #expect(changed) }
        #expect(book.circles[circle]?.members.count == 64)
        do { let changed = book.apply(try ownerRoster(members: [owner.identity] + people(64), revision: 2)); #expect(!changed) }
        #expect(book.circles[circle]?.revision == 1)

        // A first roster over the cap creates nothing, even with the owner left implicit.
        let (other, otherNonce) = CircleID.mint(owner: owner.identity)
        do { let changed = book.apply(try roster(owner, other, members: people(64), revision: 1, nonce: otherNonce)); #expect(!changed) }
        #expect(book.circles[other] == nil)
    }

    @Test func emptyRosterDissolvesAndLaterRostersAreIgnored() throws {
        var book = CircleBook()
        book.apply(try ownerRoster(members: [owner.identity, member.identity], revision: 1))
        do { let changed = book.apply(try ownerRoster(members: [], revision: 2)); #expect(changed) }
        #expect(book.circles[circle]?.dissolved == true)
        #expect(book.circles[circle]?.members.isEmpty == true)
        do { let changed = book.apply(try ownerRoster(members: [owner.identity, member.identity], revision: 3)); #expect(!changed) }
        #expect(book.circles[circle]?.dissolved == true)
        #expect(book.circles(containing: owner.identity).isEmpty)
    }

    @Test func kindIsFixedByTheFirstRoster() throws {
        var book = CircleBook()
        let friends = FriendsCircle.id(of: owner.identity)
        book.apply(try roster(owner, friends, kind: .friends, members: [owner.identity], revision: 1, nonce: nil))
        do { let changed = book.apply(try roster(owner, friends, kind: .group, members: [owner.identity, member.identity], revision: 2, nonce: nonce)); #expect(!changed) }
        #expect(book.friendsCircle(of: owner.identity)?.id == friends)
        #expect(book.friendsCircle(of: member.identity) == nil)
    }

    @Test func rosterInTheWrongScopeIsIgnored() throws {
        var book = CircleBook()
        let wrong = try owner.sign(RosterBody(circle: circle, kind: .group, name: "x", members: [owner.identity], revision: 1, nonce: nonce),
                                   kind: .roster, scope: .circle(CircleID.random()), issuedAt: 1)
        do { let changed = book.apply(wrong); #expect(!changed) }
        #expect(book.circles.isEmpty)
    }

    @Test func rebuildIsOrderIndependent() throws {
        let one = try ownerRoster(members: [owner.identity, member.identity], revision: 1, issuedAt: 10)
        let two = try ownerRoster(members: [owner.identity], revision: 2, issuedAt: 20)
        #expect(CircleBook.rebuild(from: [two, one]) == CircleBook.rebuild(from: [one, two]))
        #expect(CircleBook.rebuild(from: [two, one]).circles[circle]?.revision == 2)
        #expect(CircleBook.rebuild(from: [one, two]).circles(containing: member.identity).isEmpty)
    }

    @Test func derivedIDIsStableAndDependsOnOwnerAndNonce() {
        #expect(CircleID.derived(owner: owner.identity, nonce: nonce) == circle)
        #expect(CircleID.derived(owner: member.identity, nonce: nonce) != circle)
        #expect(CircleID.derived(owner: owner.identity, nonce: CircleNonce.random()) != circle)
        #expect(CircleID.mint(owner: owner.identity).id != circle)
        // Never collides with the owner's Friends id.
        #expect(circle != FriendsCircle.id(of: owner.identity))
    }

    @Test func nonceRoundTripsAndIsOmittedWhenNil() throws {
        let withNonce = RosterBody(circle: circle, kind: .group, name: "x", members: [], revision: 1, nonce: nonce)
        let decoded = try JSONDecoder().decode(RosterBody.self, from: try CanonicalJSON.encode(withNonce))
        #expect(decoded == withNonce)
        let without = RosterBody(circle: circle, kind: .friends, name: "x", members: [], revision: 1)
        let json = String(decoding: try CanonicalJSON.encode(without), as: UTF8.self)
        #expect(!json.contains("nonce"))
    }

    // MARK: - Open circles beside private ones

    @Test func joinInAPrivateGroupChangesNothing() throws {
        var book = CircleBook()
        book.apply(try ownerRoster(members: [owner.identity, member.identity], revision: 1))
        let before = book
        let join = try #require(RecordEnvelope(try stranger.sign(JoinBody(circle: circle), kind: .join,
                                                                 scope: .circle(circle), issuedAt: 5)))
        do { let changed = book.applyMembership(join); #expect(!changed) }
        #expect(book == before)
        #expect(book.participants(of: circle) == [owner.identity, member.identity])
        #expect(book.circles(containing: stranger.identity).isEmpty)
    }

    @Test func openRosterAboveSixtyFourModeratorsIsRefused() throws {
        var book = CircleBook()
        do { let changed = book.apply(try roster(owner, circle, kind: .open, members: [owner.identity] + people(63),
                                                 revision: 1, nonce: nonce)); #expect(changed) }
        #expect(book.circles[circle]?.members.count == 64)
        do { let changed = book.apply(try roster(owner, circle, kind: .open, members: [owner.identity] + people(64),
                                                 revision: 2, nonce: nonce)); #expect(!changed) }
        #expect(book.circles[circle]?.revision == 1)
    }

    @Test func dissolvedOpenCircleHasNoParticipants() throws {
        let group = OpenGroup()
        var book = try group.book()
        book.applyMembership(try group.join(group.alice, at: 10))
        #expect(book.participants(of: group.id) == [group.owner.identity, group.alice.identity])
        do { let changed = book.apply(try group.charter([], revision: 2)); #expect(changed) }
        #expect(book.participants(of: group.id).isEmpty)
        #expect(book.circles(containing: group.alice.identity).isEmpty)
        #expect(book.circles(containing: group.owner.identity).isEmpty)
        do { let changed = book.applyMembership(try group.join(group.bob, at: 11)); #expect(!changed) }
    }

    @Test func privateCirclesParticipantsAreTheirMembers() throws {
        var book = CircleBook()
        book.apply(try ownerRoster(members: [owner.identity, member.identity], revision: 1))
        #expect(book.participants(of: circle) == book.circles[circle]?.members)
        #expect(!book.isBanned(member.identity, in: circle))
        #expect(book.participants(of: CircleID.random()).isEmpty)
    }

    // MARK: - The owner check from the id, as the first roster seen

    @Test(arguments: RosterIDCase.allCases)
    func firstRosterMustComeFromTheIDsOwner(_ row: RosterIDCase) throws {
        var book = CircleBook()
        let record = try row.record(owner: owner, other: stranger)
        let changed = book.apply(record)
        #expect(changed == row.accepted)
        #expect((book.circles[record.body.circle] != nil) == row.accepted)
        if row.accepted { #expect(book.circles[record.body.circle]?.owner == owner.identity) }
    }
}

/// Each roster-id rule cell, signed by `owner` unless the case says otherwise, for a circle no one
/// has seen yet. Shared by `CirclesTests` (the fold) and `AuthorizationTests` (the store gate).
enum RosterIDCase: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case validGroup
    case validPersonal
    case validFriends
    case validOpen
    /// The other person signs a roster for an id derived from the owner (with the right nonce).
    case nonOwnerForDerivedID
    /// The owner signs, but the nonce is not the one the id came from.
    case wrongNonce
    /// A group roster with no nonce at all.
    case groupWithoutNonce
    /// A friends roster whose id is the other person's Friends id.
    case friendsIDOfSomeoneElse
    /// A friends roster whose id is a derived group id.
    case friendsWithDerivedID
    /// A friends roster on the right id but carrying a nonce.
    case friendsWithNonce

    var accepted: Bool {
        switch self {
        case .validGroup, .validPersonal, .validFriends, .validOpen: true
        default: false
        }
    }

    var testDescription: String { "\(rawValue): \(accepted ? "accepted" : "rejected")" }

    func record(owner: Signer, other: Signer) throws -> SignedRecord<RosterBody> {
        let (derived, nonce) = CircleID.mint(owner: owner.identity)
        let friends = FriendsCircle.id(of: owner.identity)
        let (signer, circle, kind, carried): (Signer, CircleID, CircleKind, CircleNonce?) = switch self {
        case .validGroup: (owner, derived, .group, nonce)
        case .validPersonal: (owner, derived, .personal, nonce)
        case .validFriends: (owner, friends, .friends, nil)
        case .validOpen: (owner, derived, .open, nonce)
        case .nonOwnerForDerivedID: (other, derived, .group, nonce)
        case .wrongNonce: (owner, derived, .group, CircleNonce.random())
        case .groupWithoutNonce: (owner, derived, .group, nil)
        case .friendsIDOfSomeoneElse: (owner, FriendsCircle.id(of: other.identity), .friends, nil)
        case .friendsWithDerivedID: (owner, derived, .friends, nil)
        case .friendsWithNonce: (owner, friends, .friends, nonce)
        }
        let body = RosterBody(circle: circle, kind: kind, name: "c", members: [owner.identity, other.identity],
                              revision: 1, nonce: carried)
        return try signer.sign(body, kind: .roster, scope: .circle(circle), issuedAt: 1)
    }
}

import Foundation
import Testing
@testable import SocialKernel

private struct Text: Codable, Equatable, Sendable { var text: String }

/// The owner made a group with `member` and `removed` (revision 1), then replaced `removed` with
/// `added` (revision 2). `nonMember` was never in it.
private struct World {
    let owner = Signer.ephemeral()
    let member = Signer.ephemeral()
    let nonMember = Signer.ephemeral()
    let removed = Signer.ephemeral()
    let added = Signer.ephemeral()
    let group: CircleID
    let groupNonce: CircleNonce
    let friends: CircleID
    /// The owner's personal circle of the owner and `member`.
    let personal: CircleID
    let personalNonce: CircleNonce
    var book = CircleBook()

    init() throws {
        (group, groupNonce) = CircleID.mint(owner: owner.identity)
        (personal, personalNonce) = CircleID.mint(owner: owner.identity)
        friends = FriendsCircle.id(of: owner.identity)
        func roster(_ circle: CircleID, _ kind: CircleKind, _ members: [Signer], _ revision: UInt64,
                    _ nonce: CircleNonce?) throws -> SignedRecord<RosterBody> {
            try owner.sign(RosterBody(circle: circle, kind: kind, name: "c", members: members.map(\.identity),
                                      revision: revision, nonce: nonce),
                           kind: .roster, scope: .circle(circle), issuedAt: revision)
        }
        do { let changed = book.apply(try roster(group, .group, [owner, member, removed], 1, groupNonce)); #expect(changed) }
        do { let changed = book.apply(try roster(group, .group, [owner, member, added], 2, groupNonce)); #expect(changed) }
        do { let changed = book.apply(try roster(friends, .friends, [owner, member], 1, nil)); #expect(changed) }
        do { let changed = book.apply(try roster(personal, .personal, [owner, member], 1, personalNonce)); #expect(changed) }
    }

    /// A record of `kind` in `scope`. A `roster` is a real roster body of `kind` for the circle,
    /// carrying `nonce` (revision 3, so it would apply after the world's two).
    func envelope(by signer: Signer, kind: RecordKind = .post, scope: Scope,
                  circleKind: CircleKind = .group, nonce: CircleNonce? = nil) throws -> RecordEnvelope {
        if kind == .leave, case let .circle(id) = scope {
            return try #require(RecordEnvelope(try signer.sign(LeaveBody(circle: id), kind: kind, scope: scope, issuedAt: 5)))
        }
        if kind == .roster, case let .circle(id) = scope {
            let body = RosterBody(circle: id, kind: circleKind, name: "c", members: [signer.identity], revision: 3, nonce: nonce)
            return try #require(RecordEnvelope(try signer.sign(body, kind: kind, scope: scope, issuedAt: 5)))
        }
        return try #require(RecordEnvelope(try signer.sign(Text(text: "hi"), kind: kind, scope: scope, issuedAt: 5)))
    }
}

enum Reader: String, CaseIterable, Sendable { case member, nonMember, removed, added, unidentified }
enum ScopeKind: String, CaseIterable, Sendable { case publicLog, circle, direct }

struct ReadRow: Sendable, CustomTestStringConvertible {
    let reader: Reader
    let scope: ScopeKind
    let allowed: Bool
    var testDescription: String { "\(reader.rawValue) reading \(scope.rawValue): \(allowed ? "allowed" : "refused")" }
}

/// 5 readers x 3 scopes. `publicLog` is the owner's; `circle` the group; `direct` is owner-member.
let readTable: [ReadRow] = [
    ReadRow(reader: .member, scope: .publicLog, allowed: true),
    ReadRow(reader: .nonMember, scope: .publicLog, allowed: true),
    ReadRow(reader: .removed, scope: .publicLog, allowed: true),
    ReadRow(reader: .added, scope: .publicLog, allowed: true),
    ReadRow(reader: .unidentified, scope: .publicLog, allowed: true),
    ReadRow(reader: .member, scope: .circle, allowed: true),
    ReadRow(reader: .nonMember, scope: .circle, allowed: false),
    ReadRow(reader: .removed, scope: .circle, allowed: false),
    ReadRow(reader: .added, scope: .circle, allowed: true),
    ReadRow(reader: .unidentified, scope: .circle, allowed: false),
    ReadRow(reader: .member, scope: .direct, allowed: true),       // a party
    ReadRow(reader: .nonMember, scope: .direct, allowed: false),   // a third party
    ReadRow(reader: .removed, scope: .direct, allowed: false),
    ReadRow(reader: .added, scope: .direct, allowed: false),
    ReadRow(reader: .unidentified, scope: .direct, allowed: false),
]

enum Writer: String, Sendable { case owner, member, nonMember, removed, added }

struct WriteRow: Sendable, CustomTestStringConvertible {
    let writer: Writer
    let target: String   // friends, group, direct, publicLog, unknownCircle
    let kind: RecordKind
    let allowed: Bool
    var testDescription: String { "\(writer.rawValue) writes \(kind.rawValue) to \(target): \(allowed ? "accepted" : "refused")" }
}

let writeTable: [WriteRow] = [
    WriteRow(writer: .owner, target: "friends", kind: .post, allowed: true),
    WriteRow(writer: .member, target: "friends", kind: .post, allowed: false),
    WriteRow(writer: .owner, target: "group", kind: .post, allowed: true),
    WriteRow(writer: .member, target: "group", kind: .post, allowed: true),
    WriteRow(writer: .added, target: "group", kind: .post, allowed: true),
    WriteRow(writer: .removed, target: "group", kind: .post, allowed: false),
    WriteRow(writer: .nonMember, target: "group", kind: .post, allowed: false),
    WriteRow(writer: .member, target: "direct", kind: .friendRequest, allowed: true),
    WriteRow(writer: .nonMember, target: "direct", kind: .friendRequest, allowed: false),
    WriteRow(writer: .owner, target: "publicLog", kind: .post, allowed: true),
    WriteRow(writer: .member, target: "publicLog", kind: .post, allowed: false),
    // A public log: only its owner posts; anyone may answer, and take their own answer back.
    WriteRow(writer: .member, target: "publicLog", kind: .comment, allowed: true),
    WriteRow(writer: .member, target: "publicLog", kind: .reaction, allowed: true),
    WriteRow(writer: .member, target: "publicLog", kind: .retract, allowed: true),
    WriteRow(writer: .nonMember, target: "publicLog", kind: .comment, allowed: true),
    WriteRow(writer: .nonMember, target: "publicLog", kind: .reaction, allowed: true),
    WriteRow(writer: .nonMember, target: "publicLog", kind: .retract, allowed: true),
    WriteRow(writer: .owner, target: "publicLog", kind: .comment, allowed: true),
    WriteRow(writer: .nonMember, target: "publicLog", kind: .post, allowed: false),
    WriteRow(writer: .member, target: "publicLog", kind: .profile, allowed: false),
    WriteRow(writer: .member, target: "publicLog", kind: .groupCard, allowed: false),
    WriteRow(writer: .member, target: "publicLog", kind: .invite, allowed: false),
    WriteRow(writer: .member, target: "publicLog", kind: .roster, allowed: false),
    WriteRow(writer: .member, target: "publicLog", kind: .join, allowed: false),
    WriteRow(writer: .member, target: "publicLog", kind: .ban, allowed: false),
    WriteRow(writer: .member, target: "publicLog", kind: .leave, allowed: false),
    WriteRow(writer: .owner, target: "group", kind: .roster, allowed: true),
    WriteRow(writer: .member, target: "group", kind: .roster, allowed: false),
    WriteRow(writer: .member, target: "group", kind: .leave, allowed: true),
    WriteRow(writer: .nonMember, target: "group", kind: .leave, allowed: false),
    WriteRow(writer: .member, target: "unknownCircle", kind: .post, allowed: false),
    // A roster for an id nobody has seen: only if the id is derived from its author.
    WriteRow(writer: .nonMember, target: "unknownCircle", kind: .roster, allowed: false),
    WriteRow(writer: .nonMember, target: "ownNewCircle", kind: .roster, allowed: true),
    WriteRow(writer: .owner, target: "friends", kind: .roster, allowed: true),
    WriteRow(writer: .member, target: "friends", kind: .roster, allowed: false),
    // Friends and personal circles: the owner posts; a member answers (comment, reaction, and
    // retracting their own answer; the feed fold checks a retract's target); nobody else writes.
    WriteRow(writer: .member, target: "friends", kind: .comment, allowed: true),
    WriteRow(writer: .member, target: "friends", kind: .reaction, allowed: true),
    WriteRow(writer: .member, target: "friends", kind: .retract, allowed: true),
    WriteRow(writer: .nonMember, target: "friends", kind: .comment, allowed: false),
    WriteRow(writer: .nonMember, target: "friends", kind: .reaction, allowed: false),
    WriteRow(writer: .owner, target: "friends", kind: .comment, allowed: true),
    WriteRow(writer: .owner, target: "personal", kind: .post, allowed: true),
    WriteRow(writer: .member, target: "personal", kind: .post, allowed: false),
    WriteRow(writer: .member, target: "personal", kind: .comment, allowed: true),
    WriteRow(writer: .member, target: "personal", kind: .reaction, allowed: true),
    WriteRow(writer: .member, target: "personal", kind: .retract, allowed: true),
    WriteRow(writer: .nonMember, target: "personal", kind: .comment, allowed: false),
    WriteRow(writer: .nonMember, target: "personal", kind: .reaction, allowed: false),
    WriteRow(writer: .member, target: "personal", kind: .roster, allowed: false),
    // Events: anyone who may comment may answer (`rsvp`); only the post's owner may change or
    // cancel (`eventEdit`), except in a group, where any member's is stored and the feed fold
    // ignores it unless its author wrote the post.
    WriteRow(writer: .member, target: "friends", kind: .rsvp, allowed: true),
    WriteRow(writer: .member, target: "personal", kind: .rsvp, allowed: true),
    WriteRow(writer: .member, target: "publicLog", kind: .rsvp, allowed: true),
    WriteRow(writer: .nonMember, target: "publicLog", kind: .rsvp, allowed: true),
    WriteRow(writer: .owner, target: "friends", kind: .rsvp, allowed: true),
    WriteRow(writer: .owner, target: "publicLog", kind: .rsvp, allowed: true),
    WriteRow(writer: .nonMember, target: "friends", kind: .rsvp, allowed: false),
    WriteRow(writer: .nonMember, target: "personal", kind: .rsvp, allowed: false),
    WriteRow(writer: .member, target: "group", kind: .rsvp, allowed: true),
    WriteRow(writer: .removed, target: "group", kind: .rsvp, allowed: false),
    WriteRow(writer: .nonMember, target: "group", kind: .rsvp, allowed: false),
    WriteRow(writer: .owner, target: "friends", kind: .eventEdit, allowed: true),
    WriteRow(writer: .owner, target: "personal", kind: .eventEdit, allowed: true),
    WriteRow(writer: .owner, target: "publicLog", kind: .eventEdit, allowed: true),
    WriteRow(writer: .member, target: "friends", kind: .eventEdit, allowed: false),
    WriteRow(writer: .member, target: "personal", kind: .eventEdit, allowed: false),
    WriteRow(writer: .member, target: "publicLog", kind: .eventEdit, allowed: false),
    WriteRow(writer: .nonMember, target: "publicLog", kind: .eventEdit, allowed: false),
    WriteRow(writer: .owner, target: "group", kind: .eventEdit, allowed: true),
    WriteRow(writer: .member, target: "group", kind: .eventEdit, allowed: true),
    WriteRow(writer: .nonMember, target: "group", kind: .eventEdit, allowed: false),
]

@Suite struct AuthorizationTests {
    @Test(arguments: readTable)
    func mayRead(_ row: ReadRow) throws {
        let world = try World()
        let reader: IdentityHash? = switch row.reader {
        case .member: world.member.identity
        case .nonMember: world.nonMember.identity
        case .removed: world.removed.identity
        case .added: world.added.identity
        case .unidentified: nil
        }
        let scope: Scope = switch row.scope {
        case .publicLog: .publicLog(world.owner.identity)
        case .circle: .circle(world.group)
        case .direct: .direct(world.owner.identity, world.member.identity)
        }
        #expect(Authorization.mayRead(scope, reader: reader, book: world.book) == row.allowed)
    }

    @Test(arguments: writeTable)
    func mayWrite(_ row: WriteRow) throws {
        let world = try World()
        let writer = switch row.writer {
        case .owner: world.owner
        case .member: world.member
        case .nonMember: world.nonMember
        case .removed: world.removed
        case .added: world.added
        }
        let own = CircleID.mint(owner: writer.identity)
        let (scope, circleKind, nonce): (Scope, CircleKind, CircleNonce?) = switch row.target {
        case "friends": (.circle(world.friends), .friends, nil)
        case "personal": (.circle(world.personal), .personal, world.personalNonce)
        case "group": (.circle(world.group), .group, world.groupNonce)
        case "direct": (.direct(world.owner.identity, world.member.identity), .group, nil)
        case "publicLog": (.publicLog(world.owner.identity), .group, nil)
        case "ownNewCircle": (.circle(own.id), .group, own.nonce)
        default: (.circle(CircleID.random()), .group, CircleNonce.random())
        }
        let record = try world.envelope(by: writer, kind: row.kind, scope: scope, circleKind: circleKind, nonce: nonce)
        #expect(Authorization.mayWrite(record, book: world.book) == row.allowed)
    }

    /// The roster-id rule at the store gate, for circles not in the book.
    @Test(arguments: RosterIDCase.allCases)
    func rosterForAnUnseenCircleNeedsTheIDsOwner(_ row: RosterIDCase) throws {
        let owner = Signer.ephemeral(), other = Signer.ephemeral()
        let record = try #require(RecordEnvelope(try row.record(owner: owner, other: other)))
        #expect(Authorization.mayWrite(record, book: CircleBook()) == row.accepted)
    }

    @Test func rosterKindWhoseBodyIsNotARosterIsRefused() throws {
        let world = try World()
        let own = CircleID.mint(owner: world.nonMember.identity)
        let junk = try #require(RecordEnvelope(try world.nonMember.sign(
            Text(text: "hi"), kind: .roster, scope: .circle(own.id), issuedAt: 5)))
        #expect(!Authorization.mayWrite(junk, book: world.book))
    }

    @Test func rosterNamingAnotherCircleThanItsScopeIsRefused() throws {
        let world = try World()
        let own = CircleID.mint(owner: world.nonMember.identity)
        let other = CircleID.mint(owner: world.nonMember.identity)
        let body = RosterBody(circle: own.id, kind: .group, name: "c", members: [], revision: 1, nonce: own.nonce)
        let record = try #require(RecordEnvelope(try world.nonMember.sign(body, kind: .roster, scope: .circle(other.id), issuedAt: 5)))
        #expect(!Authorization.mayWrite(record, book: world.book))
    }

    /// The one exception to `mayRead`: the newest roster, to someone an earlier roster listed and
    /// it does not.
    @Test func theRosterThatDroppedSomeoneIsServedToThemAndNothingElse() throws {
        let owner = Signer.ephemeral(), stays = Signer.ephemeral(), dropped = Signer.ephemeral(), never = Signer.ephemeral()
        let (id, nonce) = CircleID.mint(owner: owner.identity)
        func roster(_ members: [Signer], _ revision: UInt64) throws -> RecordEnvelope {
            try #require(RecordEnvelope(try owner.sign(
                RosterBody(circle: id, kind: .group, name: "c", members: members.map(\.identity), revision: revision,
                           nonce: nonce),
                kind: .roster, scope: .circle(id), issuedAt: revision)))
        }
        let first = try roster([owner, stays, dropped], 1)
        let newest = try roster([owner, stays], 2)
        let post = try #require(RecordEnvelope(try owner.sign(Text(text: "hi"), kind: .post, scope: .circle(id), issuedAt: 3)))
        let book = CircleBook.rebuild(from: [first, newest].compactMap { $0.decode(RosterBody.self) })
        let former: Set = [owner.identity, stays.identity, dropped.identity]
        #expect(Authorization.mayReadRemoval(newest, reader: dropped.identity, book: book, formerMembers: former))
        #expect(!Authorization.mayReadRemoval(first, reader: dropped.identity, book: book, formerMembers: former))
        #expect(!Authorization.mayReadRemoval(post, reader: dropped.identity, book: book, formerMembers: former))
        #expect(!Authorization.mayReadRemoval(newest, reader: stays.identity, book: book, formerMembers: former))
        #expect(!Authorization.mayReadRemoval(newest, reader: never.identity, book: book, formerMembers: former))
        #expect(!Authorization.mayReadRemoval(newest, reader: nil, book: book, formerMembers: former))
        #expect(!Authorization.mayRead(.circle(id), reader: dropped.identity, book: book))
    }

    @Test func dissolvedCircleIsReadableAndWritableByNoOne() throws {
        var world = try World()
        let end = try world.owner.sign(RosterBody(circle: world.group, kind: .group, name: "c", members: [], revision: 3,
                                                  nonce: world.groupNonce),
                                       kind: .roster, scope: .circle(world.group), issuedAt: 3)
        do { let changed = world.book.apply(end); #expect(changed) }
        #expect(!Authorization.mayRead(.circle(world.group), reader: world.member.identity, book: world.book))
        #expect(!Authorization.mayWrite(try world.envelope(by: world.owner, scope: .circle(world.group)), book: world.book))
    }
}

/// Public groups: `open` circles, `join`, `ban`, `groupCard` and `invite`. Each rule's accepting
/// case sits beside its refusing one.
@Suite struct OpenAuthorizationTests {
    let g = OpenGroup()
    let stranger = Signer.ephemeral()
    let banned = Signer.ephemeral()
    var book: CircleBook

    /// alice and bob joined; `banned` joined and was banned by the moderator.
    init() throws {
        book = try g.book()
        book.applyMembership(try g.join(g.alice, at: 10))
        book.applyMembership(try g.join(g.bob, at: 10))
        book.applyMembership(try g.join(banned, at: 10))
        book.applyMembership(try g.ban(banned.identity, by: g.moderator, at: 11))
    }

    private func post(_ signer: Signer, kind: RecordKind = .post) throws -> RecordEnvelope {
        try #require(RecordEnvelope(try signer.sign(["text": "hi"], kind: kind, scope: .circle(g.id), issuedAt: 20)))
    }

    private func pointer(name: String = "Hill Street Walkers", owner: IdentityHash? = nil) -> GroupPointer {
        GroupPointer(circle: g.id, owner: owner ?? g.owner.identity, nonce: g.nonce, name: name)
    }

    private func pointerRecord(_ kind: RecordKind, by signer: Signer, scope: Scope,
                               pointer: GroupPointer) throws -> RecordEnvelope {
        try #require(RecordEnvelope(try signer.sign(pointer, kind: kind, scope: scope, issuedAt: 20)))
    }

    // MARK: Reading

    @Test func anyoneReadsAnOpenCircle() {
        #expect(Authorization.mayRead(.circle(g.id), reader: g.alice.identity, book: book))
        #expect(Authorization.mayRead(.circle(g.id), reader: stranger.identity, book: book))
        #expect(Authorization.mayRead(.circle(g.id), reader: banned.identity, book: book))
        #expect(Authorization.mayRead(.circle(g.id), reader: nil, book: book))
    }

    @Test func aDissolvedOrUnknownOpenCircleIsReadByNoOne() throws {
        var book = book
        book.apply(try g.charter([], revision: 2))
        #expect(!Authorization.mayRead(.circle(g.id), reader: g.alice.identity, book: book))
        #expect(!Authorization.mayRead(.circle(g.id), reader: nil, book: CircleBook()))
    }

    @Test func aStrangerStillCannotReadAPrivateGroup() throws {
        let world = try World()
        #expect(!Authorization.mayRead(.circle(world.group), reader: stranger.identity, book: world.book))
        #expect(!Authorization.mayRead(.circle(world.group), reader: nil, book: world.book))
        #expect(Authorization.mayRead(.circle(world.group), reader: world.member.identity, book: world.book))
    }

    // MARK: Writing in an open circle

    @Test func onlyTheOwnerWritesTheCharter() throws {
        let owners = try #require(RecordEnvelope(try g.charter([g.owner, g.moderator, g.alice], revision: 2)))
        #expect(Authorization.mayWrite(owners, book: book))
        let forged = try #require(RecordEnvelope(try g.moderator.sign(
            RosterBody(circle: g.id, kind: .open, name: "x", members: [g.moderator.identity], revision: 9, nonce: g.nonce),
            kind: .roster, scope: .circle(g.id), issuedAt: 20)))
        #expect(!Authorization.mayWrite(forged, book: book))
    }

    @Test func aJoinNamingThisCircleIsAccepted() throws {
        #expect(Authorization.mayWrite(try g.join(stranger, at: 20), book: book))
        #expect(!Authorization.mayWrite(try g.join(stranger, at: 20, circle: CircleID.random()), book: book))
    }

    @Test func aBannedPersonsJoinIsRefused() throws {
        #expect(!Authorization.mayWrite(try g.join(banned, at: 20), book: book))
        #expect(Authorization.mayWrite(try g.join(g.alice, at: 20), book: book))
    }

    @Test func aParticipantMayLeave() throws {
        #expect(Authorization.mayWrite(try g.leave(g.alice, at: 20), book: book))
        #expect(!Authorization.mayWrite(try g.leave(stranger, at: 20), book: book))
    }

    @Test func aModeratorMayBan() throws {
        #expect(Authorization.mayWrite(try g.ban(g.alice.identity, by: g.moderator, at: 20), book: book))
        #expect(Authorization.mayWrite(try g.ban(g.alice.identity, by: g.owner, at: 20), book: book))
        #expect(!Authorization.mayWrite(try g.ban(g.alice.identity, by: g.bob, at: 20), book: book))
    }

    @Test func nobodyMayBanTheOwner() throws {
        #expect(!Authorization.mayWrite(try g.ban(g.owner.identity, by: g.moderator, at: 20), book: book))
        #expect(Authorization.mayWrite(try g.ban(g.moderator.identity, by: g.owner, at: 20), book: book))
    }

    @Test func aParticipantWritesAnyOtherKind() throws {
        #expect(Authorization.mayWrite(try post(g.alice), book: book))
        #expect(Authorization.mayWrite(try post(g.bob, kind: .comment), book: book))
        #expect(Authorization.mayWrite(try post(g.owner), book: book))
        #expect(!Authorization.mayWrite(try post(stranger), book: book))
        #expect(!Authorization.mayWrite(try post(banned), book: book))
        // A moderator who has not joined is not a participant.
        #expect(!Authorization.mayWrite(try post(g.moderator), book: book))
    }

    /// A public group: any participant may answer an event or store a change (the feed fold
    /// ignores a change unless its author wrote the post); a stranger or a banned person may not.
    @Test func aParticipantAnswersAndChangesEventsAndOutsidersDoNot() throws {
        for kind in [RecordKind.rsvp, .eventEdit] {
            #expect(Authorization.mayWrite(try post(g.alice, kind: kind), book: book))
            #expect(!Authorization.mayWrite(try post(stranger, kind: kind), book: book))
            #expect(!Authorization.mayWrite(try post(banned, kind: kind), book: book))
        }
    }

    @Test func answersIncludeRSVPButNotChanges() {
        #expect(Authorization.memberAnswerKinds == [.comment, .reaction, .retract, .rsvp])
    }

    @Test func joinAndBanInAPrivateGroupAreRefused() throws {
        let world = try World()
        let join = try #require(RecordEnvelope(try world.nonMember.sign(
            JoinBody(circle: world.group), kind: .join, scope: .circle(world.group), issuedAt: 20)))
        let ban = try #require(RecordEnvelope(try world.owner.sign(
            BanBody(circle: world.group, member: world.member.identity), kind: .ban, scope: .circle(world.group),
            issuedAt: 20)))
        #expect(!Authorization.mayWrite(join, book: world.book))
        #expect(!Authorization.mayWrite(ban, book: world.book))
        // The same records in the open circle are accepted.
        #expect(Authorization.mayWrite(try g.join(world.nonMember, at: 20), book: book))
        #expect(Authorization.mayWrite(try g.ban(g.alice.identity, by: g.owner, at: 20), book: book))
    }

    // MARK: Group cards and invitations

    @Test func aGroupCardBelongsInMyPublicLog() throws {
        let mine = Scope.publicLog(g.alice.identity)
        #expect(Authorization.mayWrite(try pointerRecord(.groupCard, by: g.alice, scope: mine, pointer: pointer()), book: book))
        #expect(!Authorization.mayWrite(try pointerRecord(.groupCard, by: g.alice, scope: .direct(g.alice.identity, g.bob.identity),
                                                          pointer: pointer()), book: book))
        #expect(!Authorization.mayWrite(try pointerRecord(.groupCard, by: g.alice, scope: .circle(g.id), pointer: pointer()),
                                        book: book))
        #expect(!Authorization.mayWrite(try pointerRecord(.groupCard, by: g.bob, scope: mine, pointer: pointer()), book: book))
    }

    @Test func anInviteBelongsInADirectScope() throws {
        let direct = Scope.direct(g.alice.identity, stranger.identity)
        #expect(Authorization.mayWrite(try pointerRecord(.invite, by: g.alice, scope: direct, pointer: pointer()), book: book))
        #expect(!Authorization.mayWrite(try pointerRecord(.invite, by: g.alice, scope: .publicLog(g.alice.identity),
                                                          pointer: pointer()), book: book))
        #expect(!Authorization.mayWrite(try pointerRecord(.invite, by: g.alice, scope: .circle(g.id), pointer: pointer()),
                                        book: book))
    }

    @Test func aPointerWhoseIdDoesNotMatchIsRefused() throws {
        let wrongOwner = pointer(owner: g.alice.identity)
        #expect(!wrongOwner.isValid)
        #expect(!Authorization.mayWrite(try pointerRecord(.groupCard, by: g.alice, scope: .publicLog(g.alice.identity),
                                                          pointer: wrongOwner), book: book))
        #expect(!Authorization.mayWrite(try pointerRecord(.invite, by: g.alice, scope: .direct(g.alice.identity, g.bob.identity),
                                                          pointer: wrongOwner), book: book))
        #expect(pointer().isValid)
    }

    @Test func aPointerWithABlankNameIsRefused() throws {
        let blank = pointer(name: " \n ")
        #expect(!blank.isValid)
        #expect(!Authorization.mayWrite(try pointerRecord(.groupCard, by: g.alice, scope: .publicLog(g.alice.identity),
                                                          pointer: blank), book: book))
    }

    @Test func aCardWhoseBodyIsNotAPointerIsRefused() throws {
        let junk = try #require(RecordEnvelope(try g.alice.sign(["text": "hi"], kind: .groupCard,
                                                                scope: .publicLog(g.alice.identity), issuedAt: 20)))
        #expect(!Authorization.mayWrite(junk, book: book))
    }

    @Test func joinAndBanOutsideACircleAreRefused() throws {
        let join = try #require(RecordEnvelope(try g.alice.sign(JoinBody(circle: g.id), kind: .join,
                                                                scope: .publicLog(g.alice.identity), issuedAt: 20)))
        let ban = try #require(RecordEnvelope(try g.owner.sign(BanBody(circle: g.id, member: g.alice.identity), kind: .ban,
                                                               scope: .direct(g.owner.identity, g.alice.identity), issuedAt: 20)))
        #expect(!Authorization.mayWrite(join, book: book))
        #expect(!Authorization.mayWrite(ban, book: book))
        // An ordinary post in the same public log is still accepted.
        let post = try #require(RecordEnvelope(try g.alice.sign(["text": "hi"], kind: .post,
                                                                scope: .publicLog(g.alice.identity), issuedAt: 20)))
        #expect(Authorization.mayWrite(post, book: book))
    }
}

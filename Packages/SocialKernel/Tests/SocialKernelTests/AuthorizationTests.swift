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

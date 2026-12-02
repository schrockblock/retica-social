import Foundation
import CryptoKit
import Testing
@testable import SocialKernel

private let me = Signer.ephemeral()
private let them = Signer.ephemeral()
private let third = Signer.ephemeral()

private func record<Body: Codable & Equatable & Sendable>(
    _ signer: Signer, _ kind: RecordKind, _ body: Body, scope: Scope? = nil, at: UInt64
) throws -> RecordEnvelope {
    let scope = scope ?? .direct(me.identity, them.identity)
    return try #require(RecordEnvelope(signer.sign(body, kind: kind, scope: scope, issuedAt: at)))
}

/// One step of a two-person table row: who wrote what, when.
struct FriendStep: Sendable, CustomStringConvertible {
    enum Who: Sendable { case me, them }
    enum Action: Sendable { case request, accept, unfriend }
    var who: Who
    var action: Action
    var at: UInt64

    var description: String { "\(who).\(action)@\(at)" }

    func envelope() throws -> RecordEnvelope {
        let (signer, other) = who == .me ? (me, them) : (them, me)
        switch action {
        case .request:
            return try record(signer, .friendRequest, FriendRequestBody(to: other.identity, note: "hi"), at: at)
        case .accept:
            return try record(signer, .friendAccept, FriendAcceptBody(to: other.identity), at: at)
        case .unfriend:
            return try record(signer, .unfriend, UnfriendBody(to: other.identity), at: at)
        }
    }
}

private func s(_ who: FriendStep.Who, _ action: FriendStep.Action, _ at: UInt64) -> FriendStep {
    FriendStep(who: who, action: action, at: at)
}

struct FriendRow: Sendable, CustomStringConvertible {
    var name: String
    var steps: [FriendStep]
    var expected: FriendBook.Status
    var description: String { name }
}

private let rows: [FriendRow] = [
    FriendRow(name: "my request alone", steps: [s(.me, .request, 1)], expected: .requestedByMe),
    FriendRow(name: "their request alone", steps: [s(.them, .request, 1)], expected: .requestedByThem),
    FriendRow(name: "my accept alone", steps: [s(.me, .accept, 1)], expected: .none),
    FriendRow(name: "their accept alone", steps: [s(.them, .accept, 1)], expected: .none),
    FriendRow(name: "my unfriend alone", steps: [s(.me, .unfriend, 1)], expected: .none),
    FriendRow(name: "their unfriend alone", steps: [s(.them, .unfriend, 1)], expected: .none),
    FriendRow(name: "my request then their accept",
              steps: [s(.me, .request, 1), s(.them, .accept, 2)], expected: .friends),
    FriendRow(name: "their request then my accept",
              steps: [s(.them, .request, 1), s(.me, .accept, 2)], expected: .friends),
    FriendRow(name: "crossed requests",
              steps: [s(.me, .request, 1), s(.them, .request, 2)], expected: .friends),
    FriendRow(name: "crossed requests at the same instant",
              steps: [s(.me, .request, 5), s(.them, .request, 5)], expected: .friends),
    FriendRow(name: "my request then my own accept",
              steps: [s(.me, .request, 1), s(.me, .accept, 2)], expected: .requestedByMe),
    FriendRow(name: "their accept before my request",
              steps: [s(.them, .accept, 1), s(.me, .request, 2)], expected: .requestedByMe),
    FriendRow(name: "friends then I unfriend",
              steps: [s(.me, .request, 1), s(.them, .accept, 2), s(.me, .unfriend, 3)], expected: .none),
    FriendRow(name: "friends then they unfriend",
              steps: [s(.me, .request, 1), s(.them, .accept, 2), s(.them, .unfriend, 3)], expected: .none),
    FriendRow(name: "unfriend then a stale accept replayed",
              steps: [s(.me, .request, 1), s(.them, .accept, 2), s(.me, .unfriend, 5), s(.them, .accept, 3)],
              expected: .none),
    FriendRow(name: "unfriend then a fresh accept with no fresh request",
              steps: [s(.me, .request, 1), s(.them, .accept, 2), s(.me, .unfriend, 3), s(.them, .accept, 4)],
              expected: .none),
    FriendRow(name: "unfriend then fresh request and accept",
              steps: [s(.me, .request, 1), s(.them, .accept, 2), s(.me, .unfriend, 3),
                      s(.them, .request, 4), s(.me, .accept, 5)],
              expected: .friends),
    FriendRow(name: "unfriend then only their fresh request",
              steps: [s(.me, .request, 1), s(.them, .accept, 2), s(.me, .unfriend, 3), s(.them, .request, 4)],
              expected: .requestedByThem),
    FriendRow(name: "their unfriend cancels my pending request",
              steps: [s(.me, .request, 1), s(.them, .unfriend, 2), s(.them, .accept, 3)], expected: .none),
    FriendRow(name: "request again while friends changes nothing",
              steps: [s(.me, .request, 1), s(.them, .accept, 2), s(.me, .request, 3)], expected: .friends),
]

@Suite struct FriendshipTests {
    @Test(arguments: rows)
    func statusTable(row: FriendRow) throws {
        let records = try row.steps.map { try $0.envelope() }
        // The fold orders by issuedAt then id, so delivery order must not matter.
        for input in [records, records.reversed()] {
            let book = FriendBook.rebuild(me: me.identity, from: input)
            #expect(book.status(of: them.identity) == row.expected, "\(row.name), input \(input.map(\.issuedAt))")
            #expect(book.friends == (row.expected == .friends ? [them.identity] : []))
            #expect(book.incoming == (row.expected == .requestedByThem ? [them.identity] : []))
            #expect(book.outgoing == (row.expected == .requestedByMe ? [them.identity] : []))
        }
    }

    /// The other side of the same records agrees.
    @Test(arguments: rows)
    func theOtherPartySeesTheMirror(row: FriendRow) throws {
        let records = try row.steps.map { try $0.envelope() }
        let mirrored: FriendBook.Status = switch row.expected {
        case .requestedByMe: .requestedByThem
        case .requestedByThem: .requestedByMe
        default: row.expected
        }
        #expect(FriendBook.rebuild(me: them.identity, from: records).status(of: me.identity) == mirrored)
    }

    @Test func requestFromSomeoneNotAPartyIsIgnored() throws {
        let intruder = try record(third, .friendRequest, FriendRequestBody(to: me.identity, note: ""), at: 1)
        let accept = try record(them, .friendAccept, FriendAcceptBody(to: me.identity), at: 2)
        let book = FriendBook.rebuild(me: me.identity, from: [intruder, accept])
        #expect(book.status(of: them.identity) == .none)
        #expect(book.status(of: third.identity) == .none)
        #expect(book.friends.isEmpty)
        // Control: the same accept after my own request does count.
        let mine = try record(me, .friendRequest, FriendRequestBody(to: them.identity, note: ""), at: 1)
        #expect(FriendBook.rebuild(me: me.identity, from: [intruder, mine, accept]).friends == [them.identity])
    }

    @Test func recordAddressedToSomeoneElseIsIgnored() throws {
        let wrongTarget = try record(them, .friendRequest, FriendRequestBody(to: third.identity, note: ""), at: 1)
        let toSelf = try record(them, .friendRequest, FriendRequestBody(to: them.identity, note: ""), at: 2)
        let book = FriendBook.rebuild(me: me.identity, from: [wrongTarget, toSelf])
        #expect(book.status(of: them.identity) == .none)
        #expect(book.incoming.isEmpty)
        // Control: addressed to me, it counts.
        let toMe = try record(them, .friendRequest, FriendRequestBody(to: me.identity, note: ""), at: 3)
        #expect(FriendBook.rebuild(me: me.identity, from: [wrongTarget, toSelf, toMe]).incoming == [them.identity])
    }

    @Test func recordWhoseBodyDoesNotMatchItsKindIsIgnored() throws {
        // An accept-shaped body under the request kind.
        let mislabelled = try record(them, .friendRequest, FriendAcceptBody(to: me.identity), at: 1)
        #expect(FriendBook.rebuild(me: me.identity, from: [mislabelled]).status(of: them.identity) == .none)

        // Friends, then a request-shaped body under the unfriend kind: not an unfriend.
        let request = try record(me, .friendRequest, FriendRequestBody(to: them.identity, note: ""), at: 1)
        let accept = try record(them, .friendAccept, FriendAcceptBody(to: me.identity), at: 2)
        let fakeUnfriend = try record(them, .unfriend, FriendRequestBody(to: me.identity, note: "x"), at: 3)
        #expect(FriendBook.rebuild(me: me.identity, from: [request, accept, fakeUnfriend])
            .status(of: them.identity) == .friends)

        // A post kind in the direct scope is not a friendship record.
        let post = try record(them, .post, FriendRequestBody(to: me.identity, note: ""), at: 4)
        #expect(FriendBook.rebuild(me: me.identity, from: [post]).status(of: them.identity) == .none)
    }

    @Test func recordOutsideTheDirectScopeIsIgnored() throws {
        let inPublic = try record(them, .friendRequest, FriendRequestBody(to: me.identity, note: ""),
                                  scope: .publicLog(them.identity), at: 1)
        let inCircle = try record(them, .friendRequest, FriendRequestBody(to: me.identity, note: ""),
                                  scope: .circle(FriendsCircle.id(of: them.identity)), at: 2)
        #expect(FriendBook.rebuild(me: me.identity, from: [inPublic, inCircle]).status(of: them.identity) == .none)
        // Control: the same request in the direct scope counts.
        let direct = try record(them, .friendRequest, FriendRequestBody(to: me.identity, note: ""), at: 3)
        #expect(FriendBook.rebuild(me: me.identity, from: [inPublic, inCircle, direct])
            .status(of: them.identity) == .requestedByThem)
    }

    @Test func otherPeoplesFriendshipsAreNotMine() throws {
        let scope = Scope.direct(them.identity, third.identity)
        let request = try record(them, .friendRequest, FriendRequestBody(to: third.identity, note: ""), scope: scope, at: 1)
        let accept = try record(third, .friendAccept, FriendAcceptBody(to: them.identity), scope: scope, at: 2)
        let book = FriendBook.rebuild(me: me.identity, from: [request, accept])
        #expect(book.friends.isEmpty)
        #expect(book.status(of: them.identity) == .none)
        #expect(book.status(of: third.identity) == .none)
        #expect(FriendBook.rebuild(me: them.identity, from: [request, accept]).friends == [third.identity])
    }

    @Test func pendingListsAreNewestFirstAndPerPerson() throws {
        let fourth = Signer.ephemeral()
        let fifth = Signer.ephemeral()
        let records = [
            try record(them, .friendRequest, FriendRequestBody(to: me.identity, note: ""), at: 10),
            try record(third, .friendRequest, FriendRequestBody(to: me.identity, note: ""),
                       scope: .direct(me.identity, third.identity), at: 20),
            try record(me, .friendRequest, FriendRequestBody(to: fourth.identity, note: ""),
                       scope: .direct(me.identity, fourth.identity), at: 5),
            try record(me, .friendRequest, FriendRequestBody(to: fifth.identity, note: ""),
                       scope: .direct(me.identity, fifth.identity), at: 7),
        ]
        let book = FriendBook.rebuild(me: me.identity, from: records)
        #expect(book.incoming == [third.identity, them.identity])
        #expect(book.outgoing == [fifth.identity, fourth.identity])
        #expect(book.status(of: fourth.identity) == .requestedByMe)
        #expect(book.status(of: third.identity) == .requestedByThem)
        #expect(book.friends.isEmpty)
    }

    @Test func friendsCircleIDIsTheHashPrefix() {
        var input = Data("friends".utf8)
        input.append(me.identity.bytes)
        let expected = Data(SHA256.hash(data: input).prefix(16))
        #expect(FriendsCircle.id(of: me.identity).bytes == expected)
        #expect(FriendsCircle.id(of: me.identity) == FriendsCircle.id(of: me.identity))
        #expect(FriendsCircle.id(of: me.identity) != FriendsCircle.id(of: them.identity))
    }

    @Test func requestNoteLimit() {
        #expect(FriendRequestBody.validNote("  hello  ") == "hello")
        #expect(FriendRequestBody.validNote(String(repeating: "a", count: 140)) != nil)
        #expect(FriendRequestBody.validNote(String(repeating: "a", count: 141)) == nil)
    }
}

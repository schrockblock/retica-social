import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
import SocialStore
@testable import SocialFeatures

/// A test-only body. Lane "friends" owns the real `PostBody`; this name never collides with it.
private struct SyncTestBody: Codable, Equatable, Sendable { var text: String }

/// What the stub mesh saw.
private final class MeshLog: Sendable {
    let deliveries = LockIsolated<[(record: RecordID, to: [IdentityHash])]>([])
    let pulls = LockIsolated<[(scope: SocialKernel.Scope, from: IdentityHash)]>([])
    let responder = LockIsolated<(@Sendable (SyncRequest, IdentityHash?) async -> SyncReply)?>(nil)
}

private func envelope<Body: Codable & Equatable & Sendable>(
    _ body: Body, by signer: Signer, kind: RecordKind = .post, scope: SocialKernel.Scope, at: UInt64 = 1_800_000_000_000
) throws -> RecordEnvelope {
    try #require(RecordEnvelope(try signer.sign(body, kind: kind, scope: scope, issuedAt: at)))
}

private func rosterRecord(_ owner: Signer, _ circle: CircleID, _ members: [Signer], kind: CircleKind = .group,
                          revision: UInt64 = 1, nonce: CircleNonce?) throws -> (SignedRecord<RosterBody>, RecordEnvelope) {
    let record = try owner.sign(
        RosterBody(circle: circle, kind: kind, name: "Hill Street", members: members.map(\.identity), revision: revision,
                   nonce: nonce),
        kind: .roster, scope: .circle(circle), issuedAt: 1_700_000_000_000 + revision)
    return (record, try #require(RecordEnvelope(record)))
}

@MainActor
@Suite struct SyncFeatureTests {
    let owner = Signer.ephemeral()
    let ada = Signer.ephemeral()
    let bea = Signer.ephemeral()
    let stranger = Signer.ephemeral()
    /// The owner's group, its id derived from the owner and `nonce`.
    let circle: CircleID
    let nonce: CircleNonce
    let recordStore: RecordStore
    let clock = TestClock()
    fileprivate let log = MeshLog()

    init() throws {
        recordStore = try RecordStore.inMemory()
        (circle, nonce) = CircleID.mint(owner: owner.identity)
    }

    /// A stub mesh: records deliveries and pulls; `pull` answers with `reply(from)` or throws.
    fileprivate func mesh(reply: @escaping @Sendable (IdentityHash) throws -> SyncReply = { _ in .empty }) -> MeshClient {
        var mesh = MeshClient()
        mesh.deliver = { [log] record, to in log.deliveries.withValue { $0.append((record.id, to)) } }
        mesh.pull = { [log] request, from in
            log.pulls.withValue { $0.append((request.scope, from)) }
            return try reply(from)
        }
        mesh.serve = { [log] responder in log.responder.setValue(responder) }
        mesh.incoming = { AsyncStream { $0.finish() } }
        mesh.hasPath = { _ in true }
        return mesh
    }

    func makeStore(me: Signer, book: CircleBook = CircleBook(), friends: Set<IdentityHash> = [],
                   mesh: MeshClient) -> TestStoreOf<SyncFeature> {
        let store = TestStore(initialState: SyncFeature.State(me: me.identity, book: book, friends: friends)) {
            SyncFeature()
        } withDependencies: { [recordStore, clock] in
            $0.meshClient = mesh
            $0.recordStore = recordStore
            $0.continuousClock = clock
            $0.date.now = Date(timeIntervalSince1970: 1_800_000_000)
        }
        store.exhaustivity = .off
        return store
    }

    func groupBook(_ members: [Signer]) throws -> CircleBook {
        var book = CircleBook()
        book.apply(try rosterRecord(owner, circle, members, nonce: nonce).0)
        return book
    }

    // MARK: - Publish

    @Test func publishToAThreeMemberCircleDeliversToExactlyTheTwoOthers() async throws {
        let store = makeStore(me: owner, book: try groupBook([owner, ada, bea]), mesh: mesh())
        let post = try envelope(SyncTestBody(text: "hi"), by: owner, scope: .circle(circle))
        await store.send(.publish(post))
        await store.receive(\.delegate.stored, [post])
        await store.finish()
        let deliveries = log.deliveries.value
        #expect(deliveries.count == 1)
        #expect(deliveries.first?.record == post.id)
        #expect(deliveries.first?.to == [ada.identity, bea.identity].sorted())
        #expect(try await recordStore.record(post.id) == post)
    }

    @Test func recipientsForEachScope() throws {
        let book = try groupBook([owner, ada, bea])
        let friends: Set = [ada.identity, stranger.identity]
        let me = owner.identity

        let publicPost = try envelope(SyncTestBody(text: "p"), by: owner, scope: .publicLog(me))
        #expect(Recipients.of(publicPost, me: me, book: book, friends: friends) == friends.sorted())

        let request = try envelope(SyncTestBody(text: "d"), by: owner, kind: .friendRequest, scope: .direct(me, stranger.identity))
        #expect(Recipients.of(request, me: me, book: book, friends: friends) == [stranger.identity])

        let circlePost = try envelope(SyncTestBody(text: "c"), by: owner, scope: .circle(circle))
        #expect(Recipients.of(circlePost, me: me, book: book, friends: friends) == [ada.identity, bea.identity].sorted())

        // A roster removing bea and adding the stranger goes to all three, so bea learns of it.
        let (_, roster2) = try rosterRecord(owner, circle, [owner, ada, stranger], revision: 2, nonce: nonce)
        #expect(Recipients.of(roster2, me: me, book: book, friends: friends)
                == [ada.identity, bea.identity, stranger.identity].sorted())

        // An unknown circle has no recipients.
        let unknown = try envelope(SyncTestBody(text: "u"), by: owner, scope: .circle(CircleID.random()))
        #expect(Recipients.of(unknown, me: me, book: book, friends: friends).isEmpty)
    }

    /// A friend's comment on the owner's Friends post goes to the whole roster but the commenter:
    /// the owner and the owner's other friends.
    @Test func aMembersCommentInAFriendsCircleGoesToEveryoneElseIncludingTheOwner() throws {
        let friendsCircle = FriendsCircle.id(of: owner.identity)
        var book = CircleBook()
        book.apply(try rosterRecord(owner, friendsCircle, [owner, ada, bea], kind: .friends, nonce: nil).0)
        let comment = try envelope(SyncTestBody(text: "me too"), by: ada, kind: .comment, scope: .circle(friendsCircle))
        #expect(Authorization.mayWrite(comment, book: book))
        #expect(Recipients.of(comment, me: ada.identity, book: book, friends: [owner.identity])
                == [owner.identity, bea.identity].sorted())
    }

    /// An answer in someone else's public log goes to them and, when I am their friend, to their
    /// other friends; never to mine.
    @Test func anAnswerInAPublicLogGoesToItsOwnerAndTheirFriendsNotMine() throws {
        let friendsCircle = FriendsCircle.id(of: owner.identity)
        var book = CircleBook()
        book.apply(try rosterRecord(owner, friendsCircle, [owner, ada, bea], kind: .friends, nonce: nil).0)
        let scope = SocialKernel.Scope.publicLog(owner.identity)
        let friends: Set = [owner.identity, stranger.identity]
        let comment = try envelope(SyncTestBody(text: "me too"), by: ada, kind: .comment, scope: scope)
        #expect(Recipients.of(comment, me: ada.identity, book: book, friends: friends)
                == [owner.identity, bea.identity].sorted())
        // Not their friend, with or without their old friends list: the owner only.
        let outside = try envelope(SyncTestBody(text: "hello"), by: stranger, kind: .comment, scope: scope)
        #expect(Recipients.of(outside, me: stranger.identity, book: book, friends: [ada.identity]) == [owner.identity])
        #expect(Recipients.of(outside, me: stranger.identity, book: CircleBook(), friends: [ada.identity])
                == [owner.identity])
        // The owner's own comment goes to their friends, as their posts do.
        let own = try envelope(SyncTestBody(text: "thanks"), by: owner, kind: .comment, scope: scope)
        #expect(Recipients.of(own, me: owner.identity, book: book, friends: [ada.identity]) == [ada.identity])
    }

    /// A nudge about a public log: from its owner about anything, from anyone else only about an
    /// answer, and only when the log is mine or a friend's.
    @Test func nudgesAboutAPublicLog() throws {
        var book = CircleBook()
        book.apply(try rosterRecord(owner, FriendsCircle.id(of: owner.identity), [owner, ada], kind: .friends,
                                    nonce: nil).0)
        func plausible(_ kind: RecordKind, from sender: IdentityHash, log: IdentityHash, me: IdentityHash) -> Bool {
            SyncFeature.nudgeIsPlausible(scope: .publicLog(log), kind: kind, sender: sender, me: me, book: book)
        }
        let (o, a, b, s) = (owner.identity, ada.identity, bea.identity, stranger.identity)
        #expect(plausible(.post, from: o, log: o, me: a))
        for kind in [RecordKind.comment, .reaction, .retract] {
            #expect(plausible(kind, from: s, log: o, me: o), "an answer to me")
            #expect(plausible(kind, from: b, log: o, me: a), "an answer to my friend")
            #expect(!plausible(kind, from: b, log: o, me: s), "an answer to someone I don't know")
        }
        for kind in [RecordKind.post, .profile, .groupCard] {
            #expect(!plausible(kind, from: s, log: o, me: o))
            #expect(!plausible(kind, from: b, log: o, me: a))
        }
    }

    /// I never ask myself for my own public log.
    @Test func myPublicLogIsFetchedFromMyFriendsOnly() {
        var state = SyncFeature.State(me: owner.identity)
        state.friends = [ada.identity]
        #expect(SyncFeature.servers(of: .publicLog(owner.identity), state: state) == [ada.identity])
        #expect(SyncFeature.servers(of: .publicLog(bea.identity), state: state) == [bea.identity, ada.identity])
    }

    // MARK: - Receive

    @Test func inlineRecordFromANonMemberIsDroppedAndNotStored() async throws {
        let store = makeStore(me: ada, book: try groupBook([owner, ada, bea]), mesh: mesh())
        let intruder = try envelope(SyncTestBody(text: "let me in"), by: stranger, scope: .circle(circle))
        await store.send(.mesh(.recordReceived(intruder.bytes, from: stranger.identity)))
        await store.finish()
        #expect(try await recordStore.record(intruder.id) == nil)
        #expect(store.state.held.isEmpty)

        // Control: a member's post in the same circle is stored.
        let fromBea = try envelope(SyncTestBody(text: "hello"), by: bea, scope: .circle(circle))
        await store.send(.mesh(.recordReceived(fromBea.bytes, from: bea.identity)))
        await store.receive(\.delegate.stored, [fromBea])
        #expect(try await recordStore.record(fromBea.id) == fromBea)
    }

    @Test func recordBeforeItsRosterIsHeldThenFiled() async throws {
        let store = makeStore(me: ada, mesh: mesh())
        let early = try envelope(SyncTestBody(text: "early"), by: bea, scope: .circle(circle))
        await store.send(.mesh(.recordReceived(early.bytes, from: bea.identity)))
        await store.finish()
        #expect(store.state.held == [early])
        #expect(try await recordStore.record(early.id) == nil)

        let (_, roster) = try rosterRecord(owner, circle, [owner, ada, bea], nonce: nonce)
        await store.send(.mesh(.recordReceived(roster.bytes, from: owner.identity)))
        await store.finish()
        #expect(store.state.held.isEmpty)
        #expect(try await recordStore.record(early.id) == early)
        #expect(try await recordStore.record(roster.id) == roster)
    }

    @Test func heldRecordFromANonMemberIsDroppedWhenTheRosterArrives() async throws {
        let store = makeStore(me: ada, mesh: mesh())
        let early = try envelope(SyncTestBody(text: "early"), by: stranger, scope: .circle(circle))
        await store.send(.mesh(.recordReceived(early.bytes, from: stranger.identity)))
        let (_, roster) = try rosterRecord(owner, circle, [owner, ada, bea], nonce: nonce)
        await store.send(.mesh(.recordReceived(roster.bytes, from: owner.identity)))
        await store.finish()
        #expect(store.state.held.isEmpty)
        #expect(try await recordStore.record(early.id) == nil)
    }

    @Test func rosterFromANonOwnerChangesNothing() async throws {
        let store = makeStore(me: ada, book: try groupBook([owner, ada, bea]), mesh: mesh())
        let before = store.state.book
        let (_, forged) = try rosterRecord(bea, circle, [bea, stranger], revision: 9, nonce: nonce)
        await store.send(.mesh(.recordReceived(forged.bytes, from: bea.identity)))
        await store.finish()
        #expect(store.state.book == before)
        #expect(try await recordStore.record(forged.id) == nil)
    }

    // MARK: - Nudges and pulls

    @Test func twoNudgesForOneScopeWithin300msCauseOnePull() async throws {
        let store = makeStore(me: ada, book: try groupBook([owner, ada, bea]), mesh: mesh())
        let first = RecordID(unchecked: Data(repeating: 1, count: 32))
        let second = RecordID(unchecked: Data(repeating: 2, count: 32))
        await store.send(.mesh(.nudged(scope: .circle(circle), record: first, kind: .post, from: bea.identity)))
        await clock.advance(by: .milliseconds(100))
        await store.send(.mesh(.nudged(scope: .circle(circle), record: second, kind: .post, from: bea.identity)))
        await clock.advance(by: .milliseconds(200))
        await store.finish()
        #expect(log.pulls.value.count == 1)
        #expect(log.pulls.value.first?.from == bea.identity)
    }

    @Test func nudgeFromSomeoneOutsideTheCircleCausesNoPull() async throws {
        let store = makeStore(me: ada, book: try groupBook([owner, ada, bea]), mesh: mesh())
        await store.send(.mesh(.nudged(scope: .circle(circle), record: RecordID(unchecked: Data(repeating: 1, count: 32)),
                                       kind: .post, from: stranger.identity)))
        await clock.advance(by: .seconds(1))
        await store.finish()
        #expect(log.pulls.value.isEmpty)
    }

    @Test func aFailedPullRetriesAt1sAnd3sThenAsksAnotherMember() async throws {
        struct Down: Error {}
        let unreachable = bea.identity
        let store = makeStore(me: ada, book: try groupBook([owner, ada, bea]),
                              mesh: mesh(reply: { from in if from == unreachable { throw Down() }; return .empty }))
        await store.send(.pullScope(.circle(circle), from: bea.identity))
        let firstAttempt = await waitUntil { log.pulls.value.count == 1 }
        #expect(firstAttempt)
        await clock.advance(by: .milliseconds(999))
        #expect(log.pulls.value.count == 1)
        await clock.advance(by: .milliseconds(1))
        let secondAttempt = await waitUntil { log.pulls.value.count == 2 }
        #expect(secondAttempt)
        await clock.advance(by: .milliseconds(2999))
        #expect(log.pulls.value.count == 2)
        await clock.advance(by: .milliseconds(1))
        await store.finish()
        #expect(log.pulls.value.map(\.from) == [bea.identity, bea.identity, bea.identity, owner.identity])
    }

    // MARK: - Serving

    @Test func responderServesOnlyThoseAllowedToRead() async throws {
        let (_, roster) = try rosterRecord(owner, circle, [owner, ada, bea], nonce: nonce)
        let circlePost = try envelope(SyncTestBody(text: "members only"), by: bea, scope: .circle(circle))
        let publicPost = try envelope(SyncTestBody(text: "everyone"), by: ada, scope: .publicLog(ada.identity))
        for record in [roster, circlePost, publicPost] { _ = try await recordStore.append(record, 1) }

        let store = makeStore(me: ada, mesh: mesh())
        await store.send(.start)
        await store.receive(\.bookLoaded)
        let served = await waitUntil { log.responder.value != nil }
        #expect(served)
        let respond = try #require(log.responder.value)

        let circleRequest = SyncRequest(scope: .circle(circle), have: [], since: 0)
        #expect(await respond(circleRequest, stranger.identity) == .empty)
        #expect(await respond(circleRequest, nil) == .empty)
        #expect(Set(await respond(circleRequest, bea.identity).records) == [roster.bytes, circlePost.bytes])
        // The have-set is honoured.
        #expect(await respond(SyncRequest(scope: .circle(circle), have: [roster.id], since: 0), bea.identity).records
                == [circlePost.bytes])

        let publicRequest = SyncRequest(scope: .publicLog(ada.identity), have: [], since: 0)
        #expect(await respond(publicRequest, nil).records == [publicPost.bytes])
        await store.finish()
    }

    // MARK: - Open circles

    /// The owner's open circle: charter listing only the owner as moderator, `joiners` joined.
    func openBook(_ joiners: [Signer], id: CircleID? = nil, nonce: CircleNonce? = nil) throws -> (CircleBook, [RecordEnvelope]) {
        let (circleID, circleNonce) = (id ?? circle, nonce ?? self.nonce)
        let (charter, charterEnvelope) = try rosterRecord(owner, circleID, [owner], kind: .open, nonce: circleNonce)
        let joins = try joiners.map {
            try envelope(JoinBody(circle: circleID), by: $0, kind: .join, scope: .circle(circleID), at: 1_750_000_000_000)
        }
        return (CircleBook.rebuild(from: [charter], membership: joins), [charterEnvelope] + joins)
    }

    @Test func openCircleRecipientsAreItsParticipantsNotItsModerators() throws {
        let (book, _) = try openBook([ada, bea])
        let post = try envelope(SyncTestBody(text: "hi all"), by: ada, scope: .circle(circle))
        #expect(Recipients.of(post, me: ada.identity, book: book, friends: [])
                == [owner.identity, bea.identity].sorted())
    }

    @Test func aNudgeAboutAnOpenCircleIAmJoiningIsPlausible() async throws {
        let (book, _) = try openBook([bea])
        let store = makeStore(me: ada, book: book, mesh: mesh())
        let nudge = MeshEvent.nudged(scope: .circle(circle), record: RecordID(unchecked: Data(repeating: 1, count: 32)),
                                     kind: .post, from: bea.identity)
        await store.send(.mesh(nudge))
        await clock.advance(by: .seconds(1))
        await store.finish()
        #expect(log.pulls.value.isEmpty, "not joined, not joining: implausible")

        await store.send(.joinStarted(circle))
        #expect(store.state.joining == [circle])
        await store.send(.mesh(nudge))
        await clock.advance(by: .seconds(1))
        await store.finish()
        // The pull, then (the circle I am joining answered) a member page from the same peer.
        #expect(log.pulls.value.first?.from == bea.identity)
        #expect(log.pulls.value.allSatisfy { $0.from == bea.identity })
        #expect(!log.pulls.value.isEmpty)

        // My join makes me a participant: no longer "joining".
        let join = try envelope(JoinBody(circle: circle), by: ada, kind: .join, scope: .circle(circle))
        await store.send(.publish(join))
        #expect(store.state.joining.isEmpty)
        #expect(store.state.book.isParticipant(ada.identity, in: circle))
        await store.receive(\.delegate.membershipChanged, circle)
        await store.finish()
    }

    @Test func reachabilityPullsSmallOpenCirclesButNotLargeOnes() async throws {
        let (smallBook, smallRecords) = try openBook([ada, bea])
        let (bigID, bigNonce) = CircleID.mint(owner: owner.identity)
        let crowd = (0..<3).map { _ in Signer.ephemeral() }
        let (_, bigRecords) = try openBook([ada, bea] + crowd, id: bigID, nonce: bigNonce)
        let all = smallRecords + bigRecords
        let book = CircleBook.rebuild(from: all.compactMap { $0.decode(RosterBody.self) },
                                      membership: all.filter { $0.kind == .join })
        #expect(smallBook.participants(of: circle).count == 3)
        #expect(book.participants(of: bigID).count == 6)
        let store = TestStore(initialState: SyncFeature.State(me: ada.identity, book: book)) {
            SyncFeature()
        } withDependencies: { [recordStore, clock] in
            $0.meshClient = mesh()
            $0.recordStore = recordStore
            $0.continuousClock = clock
            $0.date.now = Date(timeIntervalSince1970: 1_800_000_000)
            $0.spreadLimits = shrunkSpreadLimits()
        }
        store.exhaustivity = .off
        await store.send(.mesh(.peerReachable(bea.identity)))
        await store.finish()
        #expect(log.pulls.value.map(\.scope) == [.circle(circle)])
    }

    @Test func startRebuildsOpenMembershipFromTheStore() async throws {
        let (_, records) = try openBook([ada, bea])
        for record in records { _ = try await recordStore.append(record, 1) }
        let store = makeStore(me: ada, mesh: mesh())
        await store.send(.start)
        await store.receive(\.bookLoaded)
        #expect(store.state.book.participants(of: circle) == [owner.identity, ada.identity, bea.identity])
        await store.finish()
    }
}

// MARK: - Thumbnails with the pull
//
// Promise: "When I pull a post with photos, its thumbnails come in the same answer if the other
// phone has them, and they never cost me a record. A phone that does not know about thumbnails
// still syncs with me."
//
// The owner's group; the responder's store holds a text post, post P1 (photos A and B) and post
// P2 (photo C).
//
// | Request `thumbs` | Responder holds     | Cap          | Requester      | expected                                         | test |
// |------------------|---------------------|--------------|----------------|--------------------------------------------------|------|
// | (a pull I make: have, digest, want forms) | -   | -     | -              | every request has `thumbs: true`                 | aPullAsksForThumbs |
// | true             | thumbs A, B, C; screen A | standard | member        | 3 records, then thumbs A, B, C in post order; no screen | theReplyCarriesHeldThumbsAfterTheRecords |
// | true (through `.start`'s responder) | thumbs A, B, C | standard | member | the same: the feature's own blob store is used   | theReplyCarriesHeldThumbsAfterTheRecords |
// | true             | thumbs A, B, C      | records + 1 thumb | member    | every record, thumb A only                       | thumbsNeverPushOutARecord |
// | true             | thumbs A, B, C      | records only | member         | every record, no blobs                           | thumbsNeverPushOutARecord |
// | true             | thumb C only        | standard     | member         | every record, thumb C                            | aThumbTheResponderLacksIsSimplyAbsent |
// | true             | none                | standard     | member         | every record, no `blobs` key                     | aThumbTheResponderLacksIsSimplyAbsent |
// | nil (old peer)   | thumbs A, B, C      | standard     | member         | every record, no `blobs` key                     | anOldRequestGetsNoBlobs |
// | false            | thumbs A, B, C      | standard     | member         | every record, no `blobs` key                     | anOldRequestGetsNoBlobs |
// | true             | thumbs A, B, C      | standard     | not a member   | nothing at all                                   | aStrangerGetsNoThumbs |
// | true             | thumbs A, B, C; P1's author blocked here | standard | member | every record, thumb C only         | aBlockedAuthorsThumbIsNotSent |
// | true             | thumbs A, B, C; P1 retracted by its author | standard | member | every record, thumb C only       | aRetractedPostsThumbIsNotSent |
//
// | A reply I receive                         | expected, in this order                                   | test |
// |-------------------------------------------|-----------------------------------------------------------|------|
// | text post, photo post, one blob           | `stored`, `thumbsArrived([blob])`, `postStored(photo, from: server)` | aPulledPhotoPostIsReportedAfterItsThumbs |
// | old JSON without `blobs`, a photo post    | `stored`, `postStored`; no `thumbsArrived`                | anOldReplyStillDecodes |
// | a photo post I publish                    | `stored`, `postStored(post, from: nil)`                   | publishingAPhotoPostReportsItStored |
// | a text post I publish                     | `stored` only                                             | publishingAPhotoPostReportsItStored |
//
// NOT COVERED here: the bytes of a blob are not checked by the sync layer at all (MediaFeature
// matches each to a signed post and drops the rest: `MediaFeatureTests`).

@MainActor
@Suite struct SyncFeatureThumbTests {
    let owner = Signer.ephemeral()
    let ada = Signer.ephemeral()
    let bea = Signer.ephemeral()
    let stranger = Signer.ephemeral()
    let circle: CircleID
    let nonce: CircleNonce
    let recordStore: RecordStore
    let blobStore = BlobStore.inMemory()
    let clock = TestClock()
    let requests = LockIsolated<[SyncRequest]>([])
    let responder = LockIsolated<(@Sendable (SyncRequest, IdentityHash?) async -> SyncReply)?>(nil)
    let delegates = LockIsolated<[SyncFeature.Action.Delegate]>([])

    let photoA = TestPhoto(seed: 1)
    let photoB = TestPhoto(seed: 2)
    let photoC = TestPhoto(seed: 3)

    init() throws {
        recordStore = try RecordStore.inMemory()
        (circle, nonce) = CircleID.mint(owner: owner.identity)
    }

    var scope: SocialKernel.Scope { .circle(circle) }

    func mesh(reply: @escaping @Sendable (SyncRequest) throws -> SyncReply = { _ in .empty }) -> MeshClient {
        var mesh = MeshClient()
        mesh.deliver = { _, _ in }
        mesh.pull = { [requests] request, _ in
            requests.withValue { $0.append(request) }
            return try reply(request)
        }
        mesh.serve = { [responder] installed in responder.setValue(installed) }
        mesh.incoming = { AsyncStream { $0.finish() } }
        mesh.hasPath = { _ in true }
        return mesh
    }

    func makeStore(me: Signer, mesh: MeshClient, blocked: Set<IdentityHash> = []) throws -> TestStoreOf<SyncFeature> {
        var book = CircleBook()
        book.apply(try rosterRecord(owner, circle, [owner, ada, bea], nonce: nonce).0)
        let store = TestStore(initialState: SyncFeature.State(me: me.identity, book: book)) {
            CombineReducers {
                SyncFeature()
                Reduce<SyncFeature.State, SyncFeature.Action> { [delegates] _, action in
                    if case let .delegate(delegate) = action { delegates.withValue { $0.append(delegate) } }
                    return .none
                }
            }
        } withDependencies: { [recordStore, blobStore, clock] in
            $0.meshClient = mesh
            $0.recordStore = recordStore
            $0.blobStore = blobStore
            $0.blockedPeople = BlockedPeople(blocked)
            $0.continuousClock = clock
            $0.date.now = Date(timeIntervalSince1970: 1_800_000_000)
        }
        store.exhaustivity = .off
        return store
    }

    /// The roster, a text post, P1 (photos A, B) and P2 (photo C) in the responder's record store.
    /// Returns (text, P1, P2).
    func seedRecords() async throws -> (RecordEnvelope, RecordEnvelope, RecordEnvelope) {
        let roster = try rosterRecord(owner, circle, [owner, ada, bea], nonce: nonce).1
        let text = try envelope(PostBody(text: "words"), by: owner, scope: scope, at: 1_800_000_000_001)
        let p1 = try photoPost([photoA, photoB], by: ada, scope: scope, at: 1_800_000_000_002)
        let p2 = try photoPost([photoC], by: owner, scope: scope, at: 1_800_000_000_003)
        for record in [roster, text, p1, p2] { _ = try await recordStore.append(record, 1) }
        return (text, p1, p2)
    }

    func hold(_ photo: TestPhoto, _ tier: String, for post: RecordEnvelope) async throws {
        _ = try await blobStore.put(photo.data(tier), tier, post.id, post.author, false)
    }

    func holdAllThumbs(_ p1: RecordEnvelope, _ p2: RecordEnvelope) async throws {
        try await hold(photoA, "thumb", for: p1)
        try await hold(photoB, "thumb", for: p1)
        try await hold(photoC, "thumb", for: p2)
    }

    func ask(thumbs: Bool? = true, as requester: Signer? = nil, blocked: Set<IdentityHash> = [],
             maxBytes: Int = maxSyncResponseBytes) async -> SyncReply {
        await SyncFeature.respond(to: SyncRequest(scope: scope, have: [], since: 0, thumbs: thumbs),
                                  requester: (requester ?? bea).identity, store: recordStore, blobs: blobStore,
                                  blocked: blocked, maxBytes: maxBytes)
    }

    @Test func aPullAsksForThumbs() async throws {
        // The plain form.
        let someID = RecordID(unchecked: Data(repeating: 4, count: 32))
        let differing = LockIsolated(true)
        let store = try makeStore(me: ada, mesh: mesh { _ in
            // The first answer names a day that differs, so a `want` request follows.
            let first = differing.withValue { value -> Bool in
                defer { value = false }
                return value
            }
            return first ? SyncReply(records: [], differing: [DayIDs(day: 20_833, ids: [someID])]) : .empty
        })
        await store.send(.pullScope(scope, from: owner.identity))
        await store.finish()
        #expect(requests.value.count == 2)
        #expect(requests.value.first?.thumbs == true)
        #expect(requests.value.first?.want == nil)
        #expect(requests.value.last?.want == [someID])
        #expect(requests.value.last?.thumbs == true, "the want request that follows a digest answer asks too")

        // The digest form (an open circle holding more than `digestAbove` records).
        _ = try await seedRecords()
        var limits = SpreadLimits.standard
        limits.digestAbove = 0
        let digest = await SyncFeature.pullRequest(scope: scope, since: 0, digests: true, limits: limits, store: recordStore)
        #expect(digest.digest != nil)
        #expect(digest.thumbs == true)
        let listed = await SyncFeature.pullRequest(scope: scope, since: 0, digests: true, limits: .standard, store: recordStore)
        #expect(listed.digest == nil)
        #expect(listed.thumbs == true)
    }

    @Test func theReplyCarriesHeldThumbsAfterTheRecords() async throws {
        let (text, p1, p2) = try await seedRecords()
        try await holdAllThumbs(p1, p2)
        try await hold(photoA, "screen", for: p1)

        let reply = await ask()
        #expect(reply.records.count == 4, "the roster and the three posts, untouched")
        #expect(reply.records.suffix(3) == [text, p1, p2].map(\.bytes))
        #expect(reply.blobs == [photoA.data("thumb"), photoB.data("thumb"), photoC.data("thumb")])

        // The responder the feature installs uses the feature's own blob store.
        let store = try makeStore(me: owner, mesh: mesh())
        await store.send(.start)
        #expect(await waitUntil { responder.value != nil })
        let installed = try #require(responder.value)
        let served = await installed(SyncRequest(scope: scope, have: [], since: 0, thumbs: true), bea.identity)
        #expect(served.blobs == [photoA.data("thumb"), photoB.data("thumb"), photoC.data("thumb")])
        await store.finish()
    }

    @Test func thumbsNeverPushOutARecord() async throws {
        let (_, p1, p2) = try await seedRecords()
        try await holdAllThumbs(p1, p2)
        let records = await ask(thumbs: nil).records
        let withOne = encodeSyncReply(SyncReply(records: records, blobs: [photoA.data("thumb")])).count
        let alone = encodeSyncReply(SyncReply(records: records)).count

        let oneFits = await ask(maxBytes: withOne + 1)
        #expect(oneFits.records == records)
        #expect(oneFits.blobs == [photoA.data("thumb")])

        let noneFits = await ask(maxBytes: withOne)
        #expect(noneFits.records == records)
        #expect(noneFits.blobs == nil)

        let recordsJustFit = await ask(maxBytes: alone + 1)
        #expect(recordsJustFit.records == records)
        #expect(recordsJustFit.blobs == nil)
    }

    @Test func aThumbTheResponderLacksIsSimplyAbsent() async throws {
        let (_, _, p2) = try await seedRecords()
        let none = await ask()
        #expect(none.records.count == 4)
        #expect(none.blobs == nil)
        #expect(!String(decoding: encodeSyncReply(none), as: UTF8.self).contains("blobs"))

        try await hold(photoC, "thumb", for: p2)
        let one = await ask()
        #expect(one.records.count == 4)
        #expect(one.blobs == [photoC.data("thumb")])
    }

    @Test func anOldRequestGetsNoBlobs() async throws {
        let (_, p1, p2) = try await seedRecords()
        try await holdAllThumbs(p1, p2)
        // A request as an older version encodes it: no `thumbs` key at all.
        let oldJSON = try JSONEncoder().encode(SyncRequest(scope: scope, have: [], since: 0))
        #expect(!String(decoding: oldJSON, as: UTF8.self).contains("thumbs"))
        let old = try JSONDecoder().decode(SyncRequest.self, from: oldJSON)
        #expect(old.thumbs == nil)
        let reply = await SyncFeature.respond(to: old, requester: bea.identity, store: recordStore, blobs: blobStore)
        #expect(reply.records.count == 4)
        #expect(reply.blobs == nil)
        #expect(!String(decoding: encodeSyncReply(reply), as: UTF8.self).contains("blobs"))
        #expect(await ask(thumbs: false).blobs == nil)
        // The same request with thumbs gets them: the only difference is the flag.
        #expect(await ask(thumbs: true).blobs?.count == 3)
    }

    @Test func aStrangerGetsNoThumbs() async throws {
        let (_, p1, p2) = try await seedRecords()
        try await holdAllThumbs(p1, p2)
        let reply = await ask(as: stranger)
        #expect(reply.records.isEmpty)
        #expect(reply.blobs == nil)
    }

    @Test func aBlockedAuthorsThumbIsNotSent() async throws {
        let (_, p1, p2) = try await seedRecords()
        try await holdAllThumbs(p1, p2)
        let reply = await ask(blocked: [ada.identity])
        #expect(reply.records.count == 4, "the records are served as before")
        #expect(reply.blobs == [photoC.data("thumb")])
    }

    @Test func aRetractedPostsThumbIsNotSent() async throws {
        let (_, p1, p2) = try await seedRecords()
        try await holdAllThumbs(p1, p2)
        _ = try await recordStore.append(try retractRecord(of: p1, by: ada), 1)
        let reply = await ask()
        #expect(reply.records.count == 5)
        #expect(reply.blobs == [photoC.data("thumb")])

        // Someone else's "retract" of P2 does not count: it is not its author's.
        _ = try await recordStore.append(try retractRecord(of: p2, by: bea), 1)
        #expect(await ask().blobs == [photoC.data("thumb")])
    }

    @Test func aPulledPhotoPostIsReportedAfterItsThumbs() async throws {
        let text = try envelope(PostBody(text: "words"), by: owner, scope: scope, at: 1_800_000_000_001)
        let photo = try photoPost([photoA], by: owner, scope: scope, at: 1_800_000_000_002)
        let store = try makeStore(me: ada, mesh: mesh())
        let reply = SyncReply(records: [text.bytes, photo.bytes], blobs: [photoA.data("thumb")])
        await store.send(.pulled(reply, scope: scope, from: owner.identity))
        await store.finish()
        #expect(delegates.value == [
            .stored([text, photo]),
            .thumbsArrived([photoA.data("thumb")]),
            .postStored(photo.id, from: owner.identity),
        ])
    }

    @Test func anOldReplyStillDecodes() async throws {
        let photo = try photoPost([photoA], by: owner, scope: scope)
        let json = Data(#"{"records":["\#(photo.bytes.base64EncodedString())"]}"#.utf8)
        let reply = try JSONDecoder().decode(SyncReply.self, from: json)
        #expect(reply.records == [photo.bytes])
        #expect(reply.blobs == nil)

        let store = try makeStore(me: ada, mesh: mesh())
        await store.send(.pulled(reply, scope: scope, from: owner.identity))
        await store.finish()
        #expect(delegates.value == [.stored([photo]), .postStored(photo.id, from: owner.identity)])
    }

    @Test func publishingAPhotoPostReportsItStored() async throws {
        let store = try makeStore(me: owner, mesh: mesh())
        let photo = try photoPost([photoA], by: owner, scope: scope, at: 1_800_000_000_002)
        await store.send(.publish(photo))
        await store.finish()
        #expect(delegates.value == [.stored([photo]), .postStored(photo.id, from: nil)])

        delegates.setValue([])
        let text = try envelope(PostBody(text: "words"), by: owner, scope: scope, at: 1_800_000_000_003)
        await store.send(.publish(text))
        await store.finish()
        #expect(delegates.value == [.stored([text])])
    }
}

// SEEDS (`photoPostSeeded`, the photos design's "Seeds fetch `screen` on receipt")
//
// Real here: `SyncFeature` and its record store. The open circle is built from a charter and
// joins (`CircleBook.rebuild`); the standard `SpreadLimits` (64, 24 hours) are used as they are.
//
// | Circle             | Participants | Record                 | Came from   | Age            | expected                           | test |
// |--------------------|--------------|------------------------|-------------|----------------|------------------------------------|------|
// | open               | 64           | photo post             | its author  | fresh          | `postStored`, no seed              | aPhotoPostStraightFromItsAuthorIsSeededAboveTheThreshold |
// | open               | 65           | photo post             | its author  | fresh          | `postStored`, then `photoPostSeeded` | aPhotoPostStraightFromItsAuthorIsSeededAboveTheThreshold |
// | open               | 65           | photo post             | a forwarder | fresh          | `postStored`, no seed              | aForwardedPhotoPostIsNotSeeded |
// | open               | 65           | photo post, pulled     | its author  | exactly 24 h   | seeded                             | aPulledPhotoPostIsSeededOnlyWithinADay |
// | open               | 65           | photo post, pulled     | its author  | 24 h + 1 ms    | no seed                            | aPulledPhotoPostIsSeededOnlyWithinADay |
// | open               | 65           | text post              | its author  | fresh          | no seed (no `postStored` either)   | onlyAPhotoPostIsSeeded |
// | open               | 65           | the same photo post again | its author | fresh       | nothing (not new)                  | onlyAPhotoPostIsSeeded |
// | closed (private)   | 65           | -                      | -           | -              | n/a: a private group has at most `CircleBook.maxMembers` (64), never above `largeAbove`; with the threshold shrunk, `PhotoScenarios.aPostOutsideAPublicGroupIsNotSeeded` | - |
// | open               | 65           | my photo post, published | (me)      | fresh          | `postStored(from: nil)`, no seed   | myOwnPostIsNeverSeeded |
// | open               | 65           | my photo post          | "me" (an echo) | fresh       | no seed                            | myOwnPostIsNeverSeeded |

@MainActor
@Suite struct SyncFeatureSeedTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let nowMs: UInt64 = 1_800_000_000_000

    let owner = Signer.ephemeral()
    let me = Signer.ephemeral()
    let author = Signer.ephemeral()
    let forwarder = Signer.ephemeral()
    let recordStore: RecordStore
    let delegates = LockIsolated<[SyncFeature.Action.Delegate]>([])
    let photo = TestPhoto(seed: 1)

    init() throws {
        recordStore = try RecordStore.inMemory()
    }

    /// A circle of `participants` people: the owner, me, the author, the forwarder and strangers.
    /// Open: a charter and joins. Returns my store and the circle.
    func makeStore(participants: Int, me signer: Signer? = nil) throws -> (TestStoreOf<SyncFeature>, CircleID) {
        let (circle, nonce) = CircleID.mint(owner: owner.identity)
        let others = (0..<(participants - 4)).map { _ in Signer.ephemeral() }
        let people = [me, author, forwarder] + others
        let charter = try owner.sign(
            RosterBody(circle: circle, kind: .open, name: "Allotment", members: [owner.identity], revision: 1, nonce: nonce),
            kind: .roster, scope: .circle(circle), issuedAt: Self.nowMs - 5_000_000)
        var joins: [RecordEnvelope] = []
        for (index, person) in people.enumerated() {
            joins.append(try #require(RecordEnvelope(try person.sign(
                JoinBody(circle: circle), kind: .join, scope: .circle(circle),
                issuedAt: Self.nowMs - 4_000_000 + UInt64(index)))))
        }
        let book = CircleBook.rebuild(from: [charter], membership: joins)
        #expect(book.participants(of: circle).count == participants)
        var mesh = MeshClient()
        mesh.deliver = { _, _ in }
        mesh.pull = { _, _ in .empty }
        mesh.incoming = { AsyncStream { $0.finish() } }
        mesh.hasPath = { _ in true }
        let store = TestStore(initialState: SyncFeature.State(me: (signer ?? me).identity, book: book)) {
            CombineReducers {
                SyncFeature()
                Reduce<SyncFeature.State, SyncFeature.Action> { [delegates] _, action in
                    if case let .delegate(delegate) = action { delegates.withValue { $0.append(delegate) } }
                    return .none
                }
            }
        } withDependencies: { [recordStore] in
            $0.meshClient = mesh
            $0.recordStore = recordStore
            $0.outboxStore = try! OutboxStore.inMemory()
            $0.blobStore = BlobStore.inMemory()
            $0.blockedPeople = BlockedPeople()
            $0.continuousClock = TestClock()
            $0.date.now = Self.now
            $0.spreadLimits = .standard
        }
        store.exhaustivity = .off
        return (store, circle)
    }

    func post(by signer: Signer, in circle: CircleID, age: UInt64 = 1_000) throws -> RecordEnvelope {
        try photoPost([photo], by: signer, scope: .circle(circle), at: Self.nowMs - age)
    }

    func receive(_ record: RecordEnvelope, from sender: Signer, _ store: TestStoreOf<SyncFeature>) async {
        await store.send(.mesh(.recordReceived(record.bytes, from: sender.identity)))
        await store.finish()
    }

    /// The seed delegates sent so far.
    var seeded: [RecordID] {
        delegates.value.compactMap { if case let .photoPostSeeded(id) = $0 { id } else { nil } }
    }

    @Test(arguments: [64, 65])
    func aPhotoPostStraightFromItsAuthorIsSeededAboveTheThreshold(participants: Int) async throws {
        let (store, circle) = try makeStore(participants: participants)
        let photoPost = try post(by: author, in: circle)
        await receive(photoPost, from: author, store)
        if participants > 64 {
            #expect(delegates.value == [.stored([photoPost]), .postStored(photoPost.id, from: author.identity),
                                        .photoPostSeeded(photoPost.id)])
        } else {
            #expect(delegates.value == [.stored([photoPost]), .postStored(photoPost.id, from: author.identity)])
        }
    }

    @Test func aForwardedPhotoPostIsNotSeeded() async throws {
        let (store, circle) = try makeStore(participants: 65)
        let photoPost = try post(by: author, in: circle)
        await receive(photoPost, from: forwarder, store)
        #expect(delegates.value.contains(.postStored(photoPost.id, from: forwarder.identity)))
        #expect(seeded.isEmpty)
    }

    /// Exactly 24 hours (86,400,000 ms) old, and one millisecond more.
    @Test(arguments: [(UInt64(86_400_000), true), (UInt64(86_400_001), false)])
    func aPulledPhotoPostIsSeededOnlyWithinADay(age: UInt64, seeds: Bool) async throws {
        let (store, circle) = try makeStore(participants: 65)
        let photoPost = try post(by: author, in: circle, age: age)
        await store.send(.pulled(SyncReply(records: [photoPost.bytes]), scope: .circle(circle), from: author.identity))
        await store.finish()
        #expect(delegates.value.contains(.postStored(photoPost.id, from: author.identity)))
        #expect(seeded == (seeds ? [photoPost.id] : []))
    }

    @Test func onlyAPhotoPostIsSeeded() async throws {
        let (store, circle) = try makeStore(participants: 65)
        let words = try envelope(PostBody(text: "words"), by: author, scope: .circle(circle), at: Self.nowMs - 2_000)
        await receive(words, from: author, store)
        #expect(delegates.value == [.stored([words])])
        let photoPost = try post(by: author, in: circle)
        await receive(photoPost, from: author, store)
        #expect(seeded == [photoPost.id])
        // The same post again: not new, nothing is reported.
        await receive(photoPost, from: author, store)
        #expect(seeded == [photoPost.id])
    }

    @Test func myOwnPostIsNeverSeeded() async throws {
        let (store, circle) = try makeStore(participants: 65)
        let mine = try post(by: me, in: circle)
        await store.send(.publish(mine))
        await store.finish()
        #expect(delegates.value.contains(.postStored(mine.id, from: nil)))
        #expect(seeded.isEmpty)

        // My post as a peer hands it back to me (a new phone of mine, say, before it stored it):
        // straight from its author, by the sender's word, and still never seeded.
        let (fresh, freshCircle) = try makeStore(participants: 65)
        let again = try post(by: me, in: freshCircle)
        delegates.setValue([])
        await receive(again, from: me, fresh)
        #expect(delegates.value.contains(.postStored(again.id, from: me.identity)))
        #expect(seeded.isEmpty)
    }
}

/// Polls a condition, yielding between checks.
@MainActor
func waitUntil(timeout: Duration = .seconds(2), _ condition: () -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if condition() { return true }
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(2))
    }
    return condition()
}

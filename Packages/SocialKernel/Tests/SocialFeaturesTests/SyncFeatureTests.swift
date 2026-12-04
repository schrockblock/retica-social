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

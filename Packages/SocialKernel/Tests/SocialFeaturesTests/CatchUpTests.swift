import Foundation
import Testing
import CryptoKit
import ComposableArchitecture
import SocialKernel
import SocialStore
import SocialMeshTestSupport
@testable import SocialFeatures

/// What every pull the server saw, and what it answered.
private final class ServerLog: Sendable {
    let requests = LockIsolated<[SyncRequest]>([])
    let replyBytes = LockIsolated<[Int]>([])
}

/// A peer running the request as it was before the public-groups fields.
private struct OldSyncRequest: Codable, Equatable {
    var scope: SocialKernel.Scope
    var have: [RecordID]
    var since: UInt64
}

/// A peer running the reply as it was before the public-groups fields.
private struct OldSyncReply: Codable, Equatable {
    var records: [Data]
}

@MainActor
@Suite struct CatchUpTests {
    static let day = ScopeDigest.millisecondsPerDay

    /// Posts by the rig's members over the last five days, none older than the have window.
    func posts(_ rig: OpenCircleRig, count: Int, startingAt first: Int = 0) throws -> [RecordEnvelope] {
        try (first..<(first + count)).map { index in
            try rig.post(by: rig.others[index % rig.others.count], "post \(index)",
                         at: OpenCircleRig.nowMs - UInt64(index % 5) * Self.day - UInt64(index) - 10)
        }
    }

    /// A server node for `person` answering from `store` with the real responder.
    fileprivate func serve(_ rig: OpenCircleRig, as person: Signer, from store: RecordStore, log: ServerLog,
               limits: SpreadLimits = .standard) async {
        await rig.clients[person.identity]?.serve { request, requester in
            log.requests.withValue { $0.append(request) }
            let reply = await SyncFeature.respond(to: request, requester: requester, store: store, limits: limits)
            log.replyBytes.withValue { $0.append(encodeSyncReply(reply).count) }
            return reply
        }
    }

    func copy(_ records: [RecordEnvelope]) async throws -> RecordStore {
        let store = try RecordStore.inMemory()
        for record in records { _ = try await store.append(record, 1) }
        return store
    }

    // MARK: - Which form

    @Test func atTwoHundredFiftySixIdsThePullStillListsThem() async throws {
        let rig = try await OpenCircleRig.make(others: 2)
        let extra = try posts(rig, count: 256 - rig.initial.count)
        await rig.hold(extra)
        let log = ServerLog()
        await serve(rig, as: rig.owner, from: try await copy(rig.initial + extra), log: log)
        await rig.store.send(.pullScope(.circle(rig.circle), from: rig.owner.identity))
        await rig.settle()
        let request = try #require(log.requests.value.first)
        #expect(Set(request.have) == Set((rig.initial + extra).map(\.id)))
        #expect(request.have.count == 256)
        #expect(request.digest == nil)
        #expect(request.governance == nil)
    }

    @Test func atTwoHundredFiftySevenItSendsDigests() async throws {
        let rig = try await OpenCircleRig.make(others: 2)
        let extra = try posts(rig, count: 257 - rig.initial.count)
        await rig.hold(extra)
        let log = ServerLog()
        await serve(rig, as: rig.owner, from: try await copy(rig.initial + extra), log: log)
        await rig.store.send(.pullScope(.circle(rig.circle), from: rig.owner.identity))
        await rig.settle()
        let request = try #require(log.requests.value.first)
        #expect(request.have.isEmpty)
        let all = rig.initial + extra
        #expect(request.digest == ScopeDigest.days(all.map { RecordStamp(id: $0.id, issuedAt: $0.issuedAt, kind: $0.kind) }))
        #expect(request.governance == ScopeDigest.governance([rig.charter.id]))
        #expect(log.requests.value.count == 1, "identical: nothing differs, nothing wanted")
    }

    // MARK: - Responder

    @Test func onlyTheDifferingDaysAreListed() async throws {
        let rig = try await OpenCircleRig.make(others: 3)
        let extra = try posts(rig, count: 40)
        await rig.hold(extra)
        let all = rig.initial + extra
        let dropped = extra[2]   // day: now - 2 days
        let theirs = all.filter { $0.id != dropped.id }
            .map { RecordStamp(id: $0.id, issuedAt: $0.issuedAt, kind: $0.kind) }
        let request = SyncRequest(scope: .circle(rig.circle), have: [], since: 0, digest: ScopeDigest.days(theirs),
                                  governance: ScopeDigest.governance([rig.charter.id]))
        let reply = await SyncFeature.respond(to: request, requester: rig.others[0].identity, store: rig.recordStore)
        let day = ScopeDigest.day(of: dropped.issuedAt)
        let expected = all.filter { ScopeDigest.day(of: $0.issuedAt) == day }
            .sorted { ($0.issuedAt, $0.id) < ($1.issuedAt, $1.id) }
            .map(\.id)
        #expect(reply.differing == [DayIDs(day: day, ids: expected)])
        #expect(reply.records.isEmpty, "the governance digest matches")
    }

    @Test func theMissingRecordsArriveInASecondRequest() async throws {
        let rig = try await OpenCircleRig.make(others: 3)
        let shared = try posts(rig, count: 300)
        await rig.hold(shared)
        let fresh = try posts(rig, count: 3, startingAt: 1_000)
        let server = rig.others[0]
        let log = ServerLog()
        await serve(rig, as: server, from: try await copy(rig.initial + shared + fresh), log: log)

        await rig.store.send(.pullScope(.circle(rig.circle), from: server.identity))
        await rig.settle()
        #expect(log.requests.value.count == 2)
        #expect(log.requests.value.first?.digest != nil)
        #expect(Set(log.requests.value.last?.want ?? []) == Set(fresh.map(\.id)))
        for record in fresh { #expect(await rig.holds(record)) }
    }

    @Test func identicalScopesExchangeNoRecords() async throws {
        let rig = try await OpenCircleRig.make(others: 3)
        let shared = try posts(rig, count: 300)
        await rig.hold(shared)
        let server = rig.others[0]
        let log = ServerLog()
        await serve(rig, as: server, from: try await copy(rig.initial + shared), log: log)

        await rig.store.send(.pullScope(.circle(rig.circle), from: server.identity))
        await rig.settle()
        #expect(log.requests.value.count == 1)
        #expect(log.requests.value.first?.digest != nil)
        let size = try #require(log.replyBytes.value.first)
        #expect(size < 200, "an identical scope costs \(size) bytes of reply")
    }

    @Test func aBanOlderThanThirtyDaysStillArrives() async throws {
        let rig = try await OpenCircleRig.make(others: 3)
        let shared = try posts(rig, count: 300)
        await rig.hold(shared)
        let target = rig.others[1]
        let oldBan = try rig.record(BanBody(circle: rig.circle, member: target.identity), by: rig.owner, kind: .ban,
                                    at: OpenCircleRig.nowMs - 40 * Self.day)
        let server = rig.others[0]
        let log = ServerLog()
        await serve(rig, as: server, from: try await copy(rig.initial + shared + [oldBan]), log: log)

        await rig.store.send(.pullScope(.circle(rig.circle), from: server.identity))
        await rig.settle()
        #expect(await rig.holds(oldBan))
        #expect(rig.store.state.book.isBanned(target.identity, in: rig.circle))
    }

    @Test func aJoinerOfAnOldGroupGetsItsOldCharterAndBansInAPlainPull() async throws {
        let rig = try await OpenCircleRig.make(others: 3)
        let oldBan = try rig.record(BanBody(circle: rig.circle, member: rig.others[1].identity), by: rig.owner,
                                    kind: .ban, at: OpenCircleRig.nowMs - 40 * Self.day)
        await rig.hold([oldBan])
        let request = SyncRequest(scope: .circle(rig.circle), have: [], since: OpenCircleRig.nowMs - 30 * Self.day)
        let reply = await SyncFeature.respond(to: request, requester: Signer.ephemeral().identity, store: rig.recordStore)
        #expect(reply.records.contains(oldBan.bytes))
        // Listed in `have`, it is not sent again.
        let again = SyncRequest(scope: .circle(rig.circle), have: [oldBan.id], since: request.since)
        let second = await SyncFeature.respond(to: again, requester: nil, store: rig.recordStore)
        #expect(!second.records.contains(oldBan.bytes))
    }

    @Test func aStrangerAskingWantForAPrivateGroupGetsNothing() async throws {
        let owner = Signer.ephemeral()
        let member = Signer.ephemeral()
        let stranger = Signer.ephemeral()
        let (circle, nonce) = CircleID.mint(owner: owner.identity)
        let roster = try #require(RecordEnvelope(try owner.sign(
            RosterBody(circle: circle, kind: .group, name: "Private", members: [owner.identity, member.identity],
                       revision: 1, nonce: nonce),
            kind: .roster, scope: .circle(circle), issuedAt: OpenCircleRig.nowMs - 10)))
        let post = try #require(RecordEnvelope(try member.sign(PostBody(text: "members only"), kind: .post,
                                                               scope: .circle(circle), issuedAt: OpenCircleRig.nowMs - 5)))
        let store = try await copy([roster, post])
        let want = SyncRequest(scope: .circle(circle), have: [], since: 0, want: [post.id, roster.id])
        #expect(await SyncFeature.respond(to: want, requester: stranger.identity, store: store) == .empty)
        #expect(await SyncFeature.respond(to: want, requester: nil, store: store) == .empty)
        #expect(Set(await SyncFeature.respond(to: want, requester: member.identity, store: store).records)
                == [post.bytes, roster.bytes])
    }

    // MARK: - Member pages

    @Test func membersArriveInPagesOfFiveHundredAndResumeAfterRelaunch() async throws {
        var pageOfThree = SpreadLimits()
        pageOfThree.memberPage = 3
        let limits = pageOfThree
        let fabric = InMemoryFabric()
        let owner = Signer.ephemeral()
        let me = Signer.ephemeral()
        let joiners = (0..<8).map { _ in Signer.ephemeral() }
        let (circle, nonce) = CircleID.mint(owner: owner.identity)
        let longAgo = OpenCircleRig.nowMs - 40 * Self.day
        let charter = try #require(RecordEnvelope(try owner.sign(
            RosterBody(circle: circle, kind: .open, name: "Old allotment", members: [owner.identity], revision: 1,
                       nonce: nonce),
            kind: .roster, scope: .circle(circle), issuedAt: longAgo)))
        let joins = try joiners.enumerated().map { index, person in
            try #require(RecordEnvelope(try person.sign(JoinBody(circle: circle), kind: .join, scope: .circle(circle),
                                                        issuedAt: longAgo + UInt64(index) + 1)))
        }
        let serverStore = try await copy([charter] + joins)
        let log = ServerLog()
        let ownerClient = fabric.register(owner.identity)
        await ownerClient.serve { request, requester in
            log.requests.withValue { $0.append(request) }
            let reply = await SyncFeature.respond(to: request, requester: requester, store: serverStore, limits: limits)
            // The owner leaves after serving the first page.
            if request.membersPage == true, log.requests.value.filter({ $0.membersPage == true }).count == 1 {
                fabric.setOnline(owner.identity, false)
            }
            return reply
        }

        let recordStore = try RecordStore.inMemory()
        let paging = try MemberPagingStore.inMemory()
        func launch() -> StoreOf<SyncFeature> {
            let mesh = fabric.register(me.identity)
            let store = Store(initialState: SyncFeature.State(me: me.identity)) {
                SyncFeature()
            } withDependencies: {
                $0.meshClient = mesh
                $0.recordStore = recordStore
                $0.memberPagingStore = paging
                $0.continuousClock = TestClock()
                $0.date = .constant(OpenCircleRig.now)
                $0.spreadLimits = limits
            }
            store.send(.start)
            return store
        }
        let order = joiners.map(\.identity).sorted()

        let first = launch()
        first.send(.joinStarted(circle))
        first.send(.pullScope(.circle(circle), from: owner.identity))
        let firstPage = await poll(timeout: .seconds(5)) {
            let saved = try? await paging.cursor(circle)
            let idle = await MainActor.run { first.withState { $0.paging.isEmpty } }
            return saved?.after == order[2] && idle
        }
        #expect(firstPage)
        let afterFirst = try await recordStore.records(.circle(circle)).filter { $0.kind == .join }.map(\.author)
        #expect(Set(afterFirst) == Set(order.prefix(3)))
        #expect(try await paging.cursor(circle)?.done == false)

        // Relaunch with the owner back: paging resumes after the saved cursor.
        fabric.setOnline(owner.identity, true)
        let second = launch()
        let finished = await poll(timeout: .seconds(5)) {
            (try? await paging.cursor(circle))?.done == true
        }
        #expect(finished)
        let held = try await recordStore.records(.circle(circle)).filter { $0.kind == .join }.map(\.author)
        #expect(Set(held) == Set(order))
        let cursors = log.requests.value.filter { $0.membersPage == true }.map(\.membersAfter)
        #expect(cursors == [nil, order[2], order[5]])
        let participants = await MainActor.run { second.withState { $0.book.participants(of: circle) } }
        #expect(participants == Set(order).union([owner.identity]))
    }

    // MARK: - Timer

    @Test func theTimerPullsOnlyLargeCirclesFromAtMostThreeReachablePeers() async throws {
        let me = Signer.ephemeral()
        let owner = Signer.ephemeral()
        let members = (0..<6).map { _ in Signer.ephemeral() }
        let (big, bigNonce) = CircleID.mint(owner: owner.identity)
        let (small, smallNonce) = CircleID.mint(owner: owner.identity)
        func charter(_ id: CircleID, _ nonce: CircleNonce) throws -> RecordEnvelope {
            try #require(RecordEnvelope(try owner.sign(
                RosterBody(circle: id, kind: .open, name: "C", members: [owner.identity], revision: 1, nonce: nonce),
                kind: .roster, scope: .circle(id), issuedAt: OpenCircleRig.nowMs - 100)))
        }
        func join(_ person: Signer, _ id: CircleID) throws -> RecordEnvelope {
            try #require(RecordEnvelope(try person.sign(JoinBody(circle: id), kind: .join, scope: .circle(id),
                                                        issuedAt: OpenCircleRig.nowMs - 50)))
        }
        var records = [try charter(big, bigNonce), try charter(small, smallNonce)]
        records += try ([me] + members).map { try join($0, big) }
        records += try [me, members[0]].map { try join($0, small) }
        let recordStore = try await copy(records)
        // The two members the reconcile order would pick first have no path.
        let interval = OpenCircleRig.nowMs / 300_000
        let everyone = Set(members.map(\.identity)).union([owner.identity])
        let unreachable = Set(SyncFeature.reconcileOrder(everyone, me: me.identity, interval: interval).prefix(2))
        let pulls = LockIsolated<[(SocialKernel.Scope, IdentityHash)]>([])
        var mesh = MeshClient()
        mesh.deliver = { _, _ in }
        mesh.pull = { request, from in
            pulls.withValue { $0.append((request.scope, from)) }
            return .empty
        }
        mesh.serve = { _ in }
        mesh.incoming = { AsyncStream { _ in } }
        mesh.hasPath = { !unreachable.contains($0) }
        let clock = TestClock()
        let store = Store(initialState: SyncFeature.State(me: me.identity)) {
            SyncFeature()
        } withDependencies: {
            $0.meshClient = mesh
            $0.recordStore = recordStore
            $0.continuousClock = clock
            $0.date = .constant(OpenCircleRig.now)
            $0.spreadLimits = shrunkSpreadLimits()
        }
        store.send(.start)

        let expected = Array(SyncFeature.reconcileOrder(everyone, me: me.identity, interval: interval)
            .filter { !unreachable.contains($0) }
            .prefix(3))
        // Launch reconciles once.
        #expect(await poll { pulls.value.count == 3 })
        #expect(pulls.value.map(\.0) == Array(repeating: .circle(big), count: 3))
        #expect(Set(pulls.value.map(\.1)) == Set(expected))
        #expect(expected.count == 3)

        try await Task.sleep(for: .milliseconds(50))   // the timer is asleep on the test clock
        await clock.advance(by: .seconds(299))
        #expect(await poll(timeout: .milliseconds(200)) { pulls.value.count > 3 } == false)
        await clock.advance(by: .seconds(1))
        #expect(await poll { pulls.value.count == 6 })
        #expect(pulls.value.allSatisfy { $0.0 == .circle(big) && !unreachable.contains($0.1) })
        _ = store
    }

    // MARK: - Wire

    @Test func anOldPeerDecodesANewRequest() throws {
        let scope = SocialKernel.Scope.circle(CircleID(unchecked: Data(repeating: 3, count: CircleID.length)))
        let id = RecordID(unchecked: Data(repeating: 9, count: RecordID.length))
        let person = IdentityHash(unchecked: Data(repeating: 7, count: IdentityHash.length))
        let full = SyncRequest(scope: scope, have: [id], since: 42, membersOf: [person],
                               digest: [DayDigest(day: 20_000, xor: Data(repeating: 1, count: 8))],
                               governance: Data(repeating: 2, count: 8), want: [id], membersAfter: person,
                               membersPage: true)
        let encoded = try JSONEncoder().encode(full)
        // A new peer reads every field back.
        #expect(try JSONDecoder().decode(SyncRequest.self, from: encoded) == full)
        // An old peer reads the fields it knows.
        #expect(try JSONDecoder().decode(OldSyncRequest.self, from: encoded)
                == OldSyncRequest(scope: scope, have: [id], since: 42))
        // An old peer's request decodes here with every new field nil, and a plain new request
        // encodes exactly as an old one.
        let old = try JSONEncoder().encode(OldSyncRequest(scope: scope, have: [id], since: 42))
        #expect(try JSONDecoder().decode(SyncRequest.self, from: old) == SyncRequest(scope: scope, have: [id], since: 42))
        let sorted = JSONEncoder()
        sorted.outputFormatting = .sortedKeys
        #expect(try sorted.encode(SyncRequest(scope: scope, have: [id], since: 42))
                == sorted.encode(OldSyncRequest(scope: scope, have: [id], since: 42)))

        // Replies both ways.
        let reply = SyncReply(records: [Data([1, 2])], differing: [DayIDs(day: 20_000, ids: [id])], nextMember: person)
        #expect(try JSONDecoder().decode(SyncReply.self, from: encodeSyncReply(reply)) == reply)
        #expect(try JSONDecoder().decode(OldSyncReply.self, from: encodeSyncReply(reply)) == OldSyncReply(records: [Data([1, 2])]))
        let oldReply = try JSONEncoder().encode(OldSyncReply(records: [Data([3])]))
        #expect(try JSONDecoder().decode(SyncReply.self, from: oldReply) == SyncReply(records: [Data([3])]))
    }
}

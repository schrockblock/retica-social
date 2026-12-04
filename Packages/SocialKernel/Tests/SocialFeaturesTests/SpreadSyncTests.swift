import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
import SocialStore
import SocialMeshTestSupport
@testable import SocialFeatures

/// The plan's shrunk limits: large above 4 participants, 2 seeds, 2 membership seeds, forward 1.
func shrunkSpreadLimits() -> SpreadLimits {
    var limits = SpreadLimits()
    limits.largeAbove = 4
    limits.maxSeeds = 2
    limits.membershipSeeds = 2
    limits.forwardSmall = 1
    limits.forwardMedium = 1
    limits.forwardLarge = 1
    return limits
}

/// One real `SyncFeature` ("me", a participant) in an open circle, on `InMemoryFabric` with a real
/// in-memory SQLite record store and outbox. Every other participant is a bare fabric node: what
/// reaches it is read from the fabric's packet counters.
@MainActor
final class OpenCircleRig {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let nowMs: UInt64 = 1_800_000_000_000

    let fabric = InMemoryFabric()
    let owner = Signer.ephemeral()
    let me = Signer.ephemeral()
    /// Joined participants besides me and the owner.
    let others: [Signer]
    let circle: CircleID
    let nonce: CircleNonce
    let charter: RecordEnvelope
    let recordStore: RecordStore
    let outbox: OutboxStore
    let limits: SpreadLimits
    let store: TestStoreOf<SyncFeature>
    private(set) var clients: [IdentityHash: MeshClient] = [:]
    private var issued: UInt64 = OpenCircleRig.nowMs - 1_000_000
    /// The charter and every join, already in my store once `make` returns.
    let initial: [RecordEnvelope]

    static func make(others count: Int, limits: SpreadLimits = shrunkSpreadLimits(), friends: Set<IdentityHash> = [],
                     moderators: [Signer] = [], extraJoins: [Signer] = []) async throws -> OpenCircleRig {
        let rig = try OpenCircleRig(others: count, limits: limits, friends: friends, moderators: moderators,
                                    extraJoins: extraJoins)
        await rig.hold(rig.initial)
        return rig
    }

    private init(others count: Int, limits: SpreadLimits, friends: Set<IdentityHash>,
                 moderators: [Signer], extraJoins: [Signer]) throws {
        others = (0..<count).map { _ in Signer.ephemeral() }
        (circle, nonce) = CircleID.mint(owner: owner.identity)
        self.limits = limits
        recordStore = try RecordStore.inMemory()
        outbox = try OutboxStore.inMemory()
        let charterRecord = try owner.sign(
            RosterBody(circle: circle, kind: .open, name: "Allotment", members: [owner.identity] + moderators.map(\.identity),
                       revision: 1, nonce: nonce),
            kind: .roster, scope: .circle(circle), issuedAt: Self.nowMs - 5_000_000)
        charter = try #require(RecordEnvelope(charterRecord))
        var joins: [RecordEnvelope] = []
        for (index, person) in ([me] + others + extraJoins).enumerated() {
            joins.append(try #require(RecordEnvelope(try person.sign(
                JoinBody(circle: circle), kind: .join, scope: .circle(circle),
                issuedAt: Self.nowMs - 4_000_000 + UInt64(index)))))
        }
        let book = CircleBook.rebuild(from: [charterRecord], membership: joins)
        initial = [charter] + joins
        let meshForMe = fabric.register(me.identity)
        for person in [owner] + others + extraJoins + moderators where clients[person.identity] == nil {
            clients[person.identity] = fabric.register(person.identity)
        }
        let recordStore = recordStore
        let outbox = outbox
        store = TestStore(initialState: SyncFeature.State(me: me.identity, book: book, friends: friends)) {
            SyncFeature()
        } withDependencies: {
            $0.meshClient = meshForMe
            $0.recordStore = recordStore
            $0.outboxStore = outbox
            $0.continuousClock = TestClock()
            $0.date = .constant(OpenCircleRig.now)
            $0.spreadLimits = limits
        }
        store.exhaustivity = .off
    }

    /// Writes `records` straight into my store (what I already held).
    func hold(_ records: [RecordEnvelope]) async {
        for record in records { _ = try? await recordStore.append(record, 1) }
    }

    /// A node for someone outside the circle so far.
    func register(_ person: Signer) -> MeshClient {
        let client = fabric.register(person.identity)
        clients[person.identity] = client
        return client
    }

    var participants: Set<IdentityHash> { store.state.book.participants(of: circle) }

    func nextIssuedAt() -> UInt64 {
        issued += 1
        return issued
    }

    func record<Body: Codable & Equatable & Sendable>(_ body: Body, by signer: Signer, kind: RecordKind,
                                                      at: UInt64? = nil) throws -> RecordEnvelope {
        try #require(RecordEnvelope(try signer.sign(body, kind: kind, scope: .circle(circle),
                                                    issuedAt: at ?? nextIssuedAt())))
    }

    func post(by signer: Signer, _ text: String = "hello", at: UInt64? = nil) throws -> RecordEnvelope {
        try record(PostBody(text: text), by: signer, kind: .post, at: at)
    }

    /// Every effect done, and `store.state` brought up to date with what was received.
    func settle() async {
        await store.finish()
        await store.skipReceivedActions(strict: false)
    }

    func receive(_ record: RecordEnvelope, from sender: Signer) async {
        await store.send(.mesh(.recordReceived(record.bytes, from: sender.identity)))
    }

    /// Packets carrying `record` to each registered node other than me, by recipient (zero omitted).
    func packets(of record: RecordEnvelope) -> [IdentityHash: Int] {
        var out: [IdentityHash: Int] = [:]
        for person in clients.keys {
            let count = fabric.packets(of: record.id, to: person)
            if count > 0 { out[person] = count }
        }
        return out
    }

    func totalPackets(of record: RecordEnvelope) -> Int { packets(of: record).values.reduce(0, +) }

    func holds(_ record: RecordEnvelope) async -> Bool {
        ((try? await recordStore.record(record.id)) ?? nil) != nil
    }
}

@MainActor
@Suite struct SpreadSyncTests {
    // MARK: - Send

    @Test func aPostInALargeCircleGoesOnlyToSeeds() async throws {
        let rig = try await OpenCircleRig.make(others:4)
        #expect(rig.participants.count == 6)
        let post = try rig.post(by: rig.me)
        await rig.store.send(.publish(post))
        await rig.settle()
        let seeds = Spread.seeds(record: post.id, kind: .post, participants: rig.participants, interested: [],
                                 me: rig.me.identity, limits: rig.limits)
        #expect(seeds.count == 2)
        #expect(rig.packets(of: post) == Dictionary(uniqueKeysWithValues: seeds.map { ($0, 1) }))
        let rows = try await rig.outbox.rows()
        #expect(Set(rows.map(\.recipient)) == Set(seeds))
        #expect(rows.count == 2)
    }

    @Test func atTheThresholdEveryoneIsStillSent() async throws {
        let rig = try await OpenCircleRig.make(others:2)
        #expect(rig.participants.count == 4)
        let post = try rig.post(by: rig.me)
        await rig.store.send(.publish(post))
        await rig.settle()
        let everyoneElse = rig.participants.subtracting([rig.me.identity])
        #expect(rig.packets(of: post) == Dictionary(uniqueKeysWithValues: everyoneElse.map { ($0, 1) }))
    }

    @Test func oneAboveItIsSeeded() async throws {
        let rig = try await OpenCircleRig.make(others:3)
        #expect(rig.participants.count == 5)
        let post = try rig.post(by: rig.me)
        await rig.store.send(.publish(post))
        await rig.settle()
        #expect(rig.packets(of: post).count == 2)
        #expect(rig.totalPackets(of: post) == 2)
    }

    @Test func myFriendsInTheGroupAreSeededFirst() async throws {
        // Find two participants the hash would not pick, and make them (and an outsider) my friends.
        let outsider = Signer.ephemeral().identity
        let rig = try await OpenCircleRig.make(others: 6)
        let post = try rig.post(by: rig.me)
        let natural = Spread.seeds(record: post.id, kind: .post, participants: rig.participants, interested: [],
                                   me: rig.me.identity, limits: rig.limits)
        let picked = rig.others.map(\.identity).filter { !natural.contains($0) }.prefix(2)
        #expect(picked.count == 2)
        await rig.store.send(.friendsChanged(Set(picked).union([outsider])))
        await rig.store.send(.publish(post))
        await rig.settle()
        #expect(rig.packets(of: post) == Dictionary(uniqueKeysWithValues: picked.map { ($0, 1) }))
    }

    @Test func aCommentSeedsThePostAuthorAndEarlierCommenters() async throws {
        let rig = try await OpenCircleRig.make(others:6)
        let (author, earlier) = (rig.others[0], rig.others[1])
        let post = try rig.post(by: author)
        let first = try rig.record(CommentBody(post: post.id, text: "first"), by: earlier, kind: .comment)
        let elsewhere = try rig.record(CommentBody(post: RecordID(unchecked: Data(repeating: 7, count: 32)), text: "x"),
                                       by: rig.others[2], kind: .comment)
        await rig.hold([post, first, elsewhere])
        let mine = try rig.record(CommentBody(post: post.id, text: "me too"), by: rig.me, kind: .comment)
        #expect(await Interest.of(mine, friends: [], store: rig.recordStore) == [author.identity, earlier.identity])

        await rig.store.send(.publish(mine))
        await rig.settle()
        #expect(rig.packets(of: mine) == [author.identity: 1, earlier.identity: 1])
    }

    @Test func interestOfAReactionIsTheTargetsAuthorAndOfAJoinNobody() async throws {
        let rig = try await OpenCircleRig.make(others:2)
        let post = try rig.post(by: rig.others[0])
        await rig.hold([post])
        let reaction = try rig.record(ReactionBody(target: post.id, emoji: "+"), by: rig.me, kind: .reaction)
        let retract = try rig.record(RetractBody(target: post.id), by: rig.me, kind: .retract)
        let join = try rig.record(JoinBody(circle: rig.circle), by: rig.me, kind: .join)
        #expect(await Interest.of(reaction, friends: [], store: rig.recordStore) == [rig.others[0].identity])
        #expect(await Interest.of(retract, friends: [], store: rig.recordStore) == [rig.others[0].identity])
        #expect(await Interest.of(join, friends: [rig.others[1].identity], store: rig.recordStore).isEmpty)
    }

    // MARK: - Forward

    @Test func aFirstReceiptIsForwardedOnce() async throws {
        let rig = try await OpenCircleRig.make(others:6)
        let author = rig.others[0]
        let post = try rig.post(by: author)
        await rig.receive(post, from: author)
        await rig.settle()
        #expect(await rig.holds(post))
        let targets = Spread.forwardTargets(record: post.id, kind: .post, participants: rig.participants,
                                            me: rig.me.identity, excluding: [author.identity], limits: rig.limits)
        #expect(targets.count == 1)
        #expect(rig.packets(of: post) == [targets[0]: 1])
    }

    @Test func theSameRecordFromThreeForwardersIsForwardedOnce() async throws {
        let rig = try await OpenCircleRig.make(others:6)
        let post = try rig.post(by: rig.others[0])
        await rig.receive(post, from: rig.others[1])
        await rig.receive(post, from: rig.others[2])
        await rig.receive(post, from: rig.others[3])
        await rig.settle()
        #expect(try await rig.recordStore.records(.circle(rig.circle)).filter { $0.id == post.id }.count == 1)
        #expect(rig.totalPackets(of: post) == 1)
    }

    @Test func aDayOldRecordIsNotForwarded() async throws {
        let rig = try await OpenCircleRig.make(others:6)
        let day = rig.limits.forwardMaxAgeMilliseconds
        let old = try rig.post(by: rig.others[0], "old", at: OpenCircleRig.nowMs - day - 1)
        let recent = try rig.post(by: rig.others[0], "recent", at: OpenCircleRig.nowMs - day + 1)
        await rig.receive(old, from: rig.others[0])
        await rig.receive(recent, from: rig.others[0])
        await rig.settle()
        #expect(await rig.holds(old))
        #expect(rig.totalPackets(of: old) == 0)
        #expect(rig.totalPackets(of: recent) == 1, "control: a record just inside the day is forwarded")
    }

    @Test func theTwentyFirstRecordFromOneAuthorInAnHourIsStoredNotForwarded() async throws {
        var limits = shrunkSpreadLimits()
        limits.forwardsPerAuthorPerHour = 2
        let rig = try await OpenCircleRig.make(others:6, limits: limits)
        let posts = try (0..<3).map { try rig.post(by: rig.others[0], "post \($0)") }
        for post in posts { await rig.receive(post, from: rig.others[0]) }
        await rig.settle()
        #expect(posts.map { rig.totalPackets(of: $0) } == [1, 1, 0])
        #expect(await rig.holds(posts[2]))
        // Another author still gets forwarded.
        let other = try rig.post(by: rig.others[1])
        await rig.receive(other, from: rig.others[1])
        await rig.settle()
        #expect(rig.totalPackets(of: other) == 1)
    }

    @Test func forwardsNeverGoBackToTheAuthorOrSender() async throws {
        var limits = shrunkSpreadLimits()
        limits.forwardSmall = 3
        let rig = try await OpenCircleRig.make(others:5, limits: limits)
        let (author, sender) = (rig.others[0], rig.others[1])
        let posts = try (0..<10).map { try rig.post(by: author, "post \($0)") }
        for post in posts { await rig.receive(post, from: sender) }
        await rig.settle()
        for post in posts {
            let packets = rig.packets(of: post)
            #expect(packets[author.identity] == nil)
            #expect(packets[sender.identity] == nil)
            #expect(packets.count == 3)
        }
    }

    @Test func forwardsWriteNoOutboxRows() async throws {
        let rig = try await OpenCircleRig.make(others:6)
        let post = try rig.post(by: rig.others[0])
        await rig.receive(post, from: rig.others[0])
        await rig.settle()
        #expect(rig.totalPackets(of: post) == 1)
        #expect(try await rig.outbox.rows().isEmpty)
    }

    @Test func aJoinIsNeverForwarded() async throws {
        let rig = try await OpenCircleRig.make(others:6)
        let newcomer = Signer.ephemeral()
        _ = rig.register(newcomer)
        let join = try rig.record(JoinBody(circle: rig.circle), by: newcomer, kind: .join)
        await rig.receive(join, from: newcomer)
        await rig.settle()
        #expect(await rig.holds(join))
        #expect(rig.participants.contains(newcomer.identity))
        #expect(rig.totalPackets(of: join) == 0)
    }

    @Test func aBanIsForwardedToThree() async throws {
        let rig = try await OpenCircleRig.make(others:6)
        let target = rig.others[5]
        let ban = try rig.record(BanBody(circle: rig.circle, member: target.identity), by: rig.owner, kind: .ban)
        await rig.receive(ban, from: rig.owner)
        await rig.settle()
        #expect(rig.store.state.book.isBanned(target.identity, in: rig.circle))
        let packets = rig.packets(of: ban)
        #expect(packets.count == 3)
        #expect(packets.values.allSatisfy { $0 == 1 })
        #expect(packets[rig.owner.identity] == nil)
        #expect(packets[target.identity] == nil)
    }

    // MARK: - Accept

    @Test func aPostFromAnUnknownAuthorIsHeldThenFiledWhenTheirJoinArrives() async throws {
        let rig = try await OpenCircleRig.make(others:6)
        let stranger = Signer.ephemeral()
        _ = rig.register(stranger)
        let forwarder = rig.others[0]
        let join = try rig.record(JoinBody(circle: rig.circle), by: stranger, kind: .join)
        let asked = LockIsolated<[SyncRequest]>([])
        await rig.clients[forwarder.identity]?.serve { request, _ in
            asked.withValue { $0.append(request) }
            return SyncReply(records: [join.bytes])
        }
        let post = try rig.post(by: stranger)
        await rig.receive(post, from: forwarder)
        #expect(rig.store.state.held == [post])
        await rig.settle()
        #expect(asked.value.map(\.membersOf) == [[stranger.identity]])
        #expect(asked.value.first?.scope == .circle(rig.circle))
        #expect(rig.store.state.held.isEmpty)
        #expect(await rig.holds(join))
        #expect(await rig.holds(post))
        #expect(rig.store.state.membersAsked.isEmpty)
    }

    @Test func aPostFromABannedAuthorIsDropped() async throws {
        let rig = try await OpenCircleRig.make(others:6)
        let banned = rig.others[0]
        let ban = try rig.record(BanBody(circle: rig.circle, member: banned.identity), by: rig.owner, kind: .ban)
        await rig.receive(ban, from: rig.owner)
        await rig.settle()
        let asked = LockIsolated(0)
        await rig.clients[rig.others[1].identity]?.serve { _, _ in
            asked.withValue { $0 += 1 }
            return .empty
        }
        let post = try rig.post(by: banned)
        await rig.receive(post, from: rig.others[1])
        await rig.settle()
        #expect(await rig.holds(post) == false)
        #expect(rig.store.state.held.isEmpty)
        #expect(asked.value == 0)
        #expect(rig.totalPackets(of: post) == 0)
    }

    @Test func aModeratorChangeRevivesAnEarlierBan() async throws {
        let moderator = Signer.ephemeral()
        let rig = try await OpenCircleRig.make(others:2, moderators: [moderator], extraJoins: [moderator])
        let target = rig.others[0]
        func charter(_ revision: UInt64, _ moderators: [Signer]) throws -> RecordEnvelope {
            try rig.record(RosterBody(circle: rig.circle, kind: .open, name: "Allotment",
                                      members: [rig.owner.identity] + moderators.map(\.identity),
                                      revision: revision, nonce: rig.nonce),
                           by: rig.owner, kind: .roster)
        }
        let ban = try rig.record(BanBody(circle: rig.circle, member: target.identity), by: moderator, kind: .ban)
        await rig.receive(ban, from: moderator)
        await rig.settle()
        #expect(!rig.participants.contains(target.identity))

        await rig.receive(try charter(2, []), from: rig.owner)
        await rig.store.receive(\.delegate.membershipChanged, rig.circle)
        await rig.settle()
        #expect(rig.participants.contains(target.identity), "demoting the ban's author voids it")

        await rig.receive(try charter(3, [moderator]), from: rig.owner)
        await rig.settle()
        #expect(!rig.participants.contains(target.identity), "promoting them again revives it")
    }

    // MARK: - Serve

    @Test func membersOfReturnsOnlyThatPersonsMembershipRecords() async throws {
        let rig = try await OpenCircleRig.make(others:3)
        let (ada, bea, cal) = (rig.others[0], rig.others[1], rig.others[2])
        let adaLeave = try rig.record(LeaveBody(circle: rig.circle), by: ada, kind: .leave)
        let adaRejoin = try rig.record(JoinBody(circle: rig.circle), by: ada, kind: .join)
        let adaPost = try rig.post(by: ada)
        let calBan = try rig.record(BanBody(circle: rig.circle, member: cal.identity), by: rig.owner, kind: .ban)
        let beaPost = try rig.post(by: bea)
        await rig.hold([adaLeave, adaRejoin, adaPost, calBan, beaPost])

        // `since` in the future: membership records are served whatever their age.
        let ask = SyncRequest(scope: .circle(rig.circle), have: [], since: OpenCircleRig.nowMs * 2,
                              membersOf: [ada.identity])
        let reply = await SyncFeature.respond(to: ask, requester: rig.me.identity, store: rig.recordStore)
        #expect(Set(reply.records) == [adaLeave.bytes, adaRejoin.bytes])

        let askCal = SyncRequest(scope: .circle(rig.circle), have: [], since: 0, membersOf: [cal.identity])
        let calReply = await SyncFeature.respond(to: askCal, requester: nil, store: rig.recordStore)
        #expect(calReply.records == [calBan.bytes], "a banned person's join is not served; the ban is")
    }

    @Test func aBannedAuthorsPostsAreNotServed() async throws {
        let rig = try await OpenCircleRig.make(others:3)
        let (ada, banned) = (rig.others[0], rig.others[1])
        let adaPost = try rig.post(by: ada)
        let bannedPost = try rig.post(by: banned)
        let bannedLeave = try rig.record(LeaveBody(circle: rig.circle), by: banned, kind: .leave)
        let ban = try rig.record(BanBody(circle: rig.circle, member: banned.identity), by: rig.owner, kind: .ban)
        await rig.hold([adaPost, bannedPost, bannedLeave, ban])

        let request = SyncRequest(scope: .circle(rig.circle), have: [], since: 0)
        let served = Set(await SyncFeature.respond(to: request, requester: ada.identity, store: rig.recordStore).records)
        #expect(served.contains(adaPost.bytes))
        #expect(served.contains(ban.bytes))
        #expect(served.contains(bannedLeave.bytes), "their leave is still served")
        #expect(!served.contains(bannedPost.bytes))
        #expect(served.allSatisfy { RecordEnvelope(storedBytes: $0)?.author != banned.identity || $0 == bannedLeave.bytes })

        // A lifted ban serves them again.
        let lift = try rig.record(BanBody(circle: rig.circle, member: banned.identity, lifted: true), by: rig.owner, kind: .ban)
        await rig.hold([lift])
        let after = Set(await SyncFeature.respond(to: request, requester: ada.identity, store: rig.recordStore).records)
        #expect(after.contains(bannedPost.bytes))
    }
}

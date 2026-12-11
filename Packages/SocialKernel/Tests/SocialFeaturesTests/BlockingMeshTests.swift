import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
@testable import SocialFeatures

/// The one network boundary (`MeshClient.blocking`), against a recording base client. The whole-phone
/// behaviour is in `BlockScenarios`; these pin each rule of the decorator on its own, including the
/// two the fabric cannot stage (a pull that returns after the block, an unknown event case).
@Suite struct BlockingMeshTests {
    let me = Signer.ephemeral()
    let bob = Signer.ephemeral()
    let cal = Signer.ephemeral()

    final class Recorder: Sendable {
        let delivered = LockIsolated<[(RecordID, [IdentityHash])]>([])
        let pulled = LockIsolated<[IdentityHash]>([])
        let responder = LockIsolated<(@Sendable (SyncRequest, IdentityHash?) async -> SyncReply)?>(nil)
    }

    func base(_ recorder: Recorder, events: [MeshEvent] = [], reply: SyncReply = SyncReply(records: [Data([1])]),
              beforeReply: @escaping @Sendable () async -> Void = {}) -> MeshClient {
        var client = MeshClient()
        client.deliver = { record, to in recorder.delivered.withValue { $0.append((record.id, to)) } }
        client.pull = { _, peer in
            recorder.pulled.withValue { $0.append(peer) }
            await beforeReply()
            return reply
        }
        client.serve = { responder in recorder.responder.setValue(responder) }
        client.incoming = {
            AsyncStream { continuation in
                for event in events { continuation.yield(event) }
                continuation.finish()
            }
        }
        return client
    }

    func sign<B: Codable & Equatable & Sendable>(_ signer: Signer, _ body: B, _ kind: RecordKind,
                                                 _ scope: SocialKernel.Scope) throws -> RecordEnvelope {
        try #require(RecordEnvelope(try signer.sign(body, kind: kind, scope: scope, issuedAt: 1_800_000_000_000)))
    }

    // MARK: - deliver

    @Test func deliverLeavesBlockedPeopleOutOfAPostsRecipients() async throws {
        let recorder = Recorder()
        let mesh = base(recorder).blocking(BlockedPeople([bob.identity]))
        let post = try sign(me, PostBody(text: "Hi"), .post, .publicLog(me.identity))
        await mesh.deliver(post, [bob.identity, cal.identity])
        #expect(recorder.delivered.value.map(\.1) == [[cal.identity]])
        // Only a blocked person: nothing is sent at all.
        await mesh.deliver(post, [bob.identity])
        #expect(recorder.delivered.value.count == 1)
    }

    @Test func theUnfriendAndARosterThatDropsThemStillReachABlockedPerson() async throws {
        let recorder = Recorder()
        let mesh = base(recorder).blocking(BlockedPeople([bob.identity]))
        let unfriend = try sign(me, UnfriendBody(to: bob.identity), .unfriend, .direct(me.identity, bob.identity))
        let circle = FriendsCircle.id(of: me.identity)
        let dropping = try sign(me, RosterBody(circle: circle, kind: .friends, name: "Friends",
                                               members: [me.identity, cal.identity], revision: 2),
                                .roster, .circle(circle))
        let keeping = try sign(me, RosterBody(circle: circle, kind: .friends, name: "Friends",
                                              members: [me.identity, bob.identity, cal.identity], revision: 3),
                               .roster, .circle(circle))
        await mesh.deliver(unfriend, [bob.identity])
        await mesh.deliver(dropping, [bob.identity, cal.identity])
        await mesh.deliver(keeping, [bob.identity, cal.identity])
        #expect(recorder.delivered.value.map(\.1) == [[bob.identity], [bob.identity, cal.identity], [cal.identity]])
    }

    // MARK: - pull

    @Test func pullFromABlockedServerThrowsWithoutAsking() async throws {
        let recorder = Recorder()
        let mesh = base(recorder).blocking(BlockedPeople([bob.identity]))
        let request = SyncRequest(scope: .publicLog(bob.identity), have: [], since: 0)
        await #expect(throws: BlockedPeerError(peer: bob.identity)) { try await mesh.pull(request, bob.identity) }
        #expect(recorder.pulled.value.isEmpty)
        // Someone else is asked as before.
        #expect(try await mesh.pull(request, cal.identity) == SyncReply(records: [Data([1])]))
    }

    /// A pull already on the wire when I block its server: the reply is dropped.
    @Test func aReplyArrivingAfterTheBlockIsDropped() async throws {
        let recorder = Recorder()
        let blocked = BlockedPeople()
        let mesh = base(recorder, beforeReply: { blocked.set([self.bob.identity]) }).blocking(blocked)
        let request = SyncRequest(scope: .publicLog(bob.identity), have: [], since: 0)
        await #expect(throws: BlockedPeerError(peer: bob.identity)) { try await mesh.pull(request, bob.identity) }
        #expect(recorder.pulled.value == [bob.identity])
    }

    // MARK: - serve

    @Test func aBlockedRequesterIsServedOnlyWhatEndsOurTiesAndOthersEverything() async throws {
        let recorder = Recorder()
        let mesh = base(recorder).blocking(BlockedPeople([bob.identity]))
        let circle = FriendsCircle.id(of: me.identity)
        let post = try sign(me, PostBody(text: "Hi"), .post, .publicLog(me.identity))
        let dropping = try sign(me, RosterBody(circle: circle, kind: .friends, name: "Friends",
                                               members: [me.identity, cal.identity], revision: 2),
                                .roster, .circle(circle))
        let keeping = try sign(me, RosterBody(circle: circle, kind: .friends, name: "Friends",
                                              members: [me.identity, bob.identity], revision: 1),
                               .roster, .circle(circle))
        let unfriendBob = try sign(me, UnfriendBody(to: bob.identity), .unfriend, .direct(me.identity, bob.identity))
        let unfriendCal = try sign(me, UnfriendBody(to: cal.identity), .unfriend, .direct(me.identity, cal.identity))
        let full = SyncReply(records: [post, dropping, keeping, unfriendBob, unfriendCal].map(\.bytes) + [Data([7])])
        await mesh.serve { _, _ in full }
        let responder = try #require(recorder.responder.value)
        let request = SyncRequest(scope: .publicLog(me.identity), have: [], since: 0)
        #expect(await responder(request, bob.identity) == SyncReply(records: [dropping.bytes, unfriendBob.bytes]))
        #expect(await responder(request, cal.identity) == full)
        #expect(await responder(request, nil) == full)
    }

    // MARK: - incoming

    @Test func incomingDropsABlockedAuthorsRecordsAndNudgesButNotMembershipChanges() async throws {
        let (group, nonce) = CircleID.mint(owner: bob.identity)
        let post = try sign(bob, PostBody(text: "Hi"), .post, .circle(group))
        let relayed = try sign(bob, PostBody(text: "Relayed"), .post, .circle(group))
        let roster = try sign(bob, RosterBody(circle: group, kind: .group, name: "g",
                                              members: [bob.identity, me.identity], revision: 2, nonce: nonce),
                              .roster, .circle(group))
        let leave = try sign(bob, LeaveBody(circle: group), .leave, .circle(group))
        let calsPost = try sign(cal, PostBody(text: "Cal"), .post, .circle(group))
        let events: [MeshEvent] = [
            .recordReceived(post.bytes, from: bob.identity),
            .recordReceived(relayed.bytes, from: cal.identity),          // author blocked, relayed by Cal
            .recordReceived(roster.bytes, from: bob.identity),
            .recordReceived(leave.bytes, from: bob.identity),
            .recordReceived(calsPost.bytes, from: bob.identity),         // author not blocked
            .recordReceived(Data("not json".utf8), from: bob.identity),  // left for the sync layer to refuse
            .nudged(scope: .circle(group), record: post.id, kind: .post, from: bob.identity),
            .nudged(scope: .circle(group), record: roster.id, kind: .roster, from: bob.identity),
            .nudged(scope: .circle(group), record: leave.id, kind: .leave, from: bob.identity),
            .nudged(scope: .circle(group), record: calsPost.id, kind: .post, from: cal.identity),
            .peerReachable(bob.identity),
            .transportOnline,
        ]
        let mesh = base(Recorder(), events: events).blocking(BlockedPeople([bob.identity]))
        var passed: [MeshEvent] = []
        for await event in mesh.incoming() { passed.append(event) }
        #expect(passed == [
            .recordReceived(roster.bytes, from: bob.identity),
            .recordReceived(leave.bytes, from: bob.identity),
            .recordReceived(calsPost.bytes, from: bob.identity),
            .recordReceived(Data("not json".utf8), from: bob.identity),
            .nudged(scope: .circle(group), record: roster.id, kind: .roster, from: bob.identity),
            .nudged(scope: .circle(group), record: leave.id, kind: .leave, from: bob.identity),
            .nudged(scope: .circle(group), record: calsPost.id, kind: .post, from: cal.identity),
            .peerReachable(bob.identity),
            .transportOnline,
        ])
    }

    @Test func nothingBlockedPassesEverything() async throws {
        let post = try sign(bob, PostBody(text: "Hi"), .post, .publicLog(bob.identity))
        let events: [MeshEvent] = [.recordReceived(post.bytes, from: bob.identity),
                                   .nudged(scope: .publicLog(bob.identity), record: post.id, kind: .post, from: bob.identity)]
        let recorder = Recorder()
        let mesh = base(recorder, events: events).blocking(BlockedPeople())
        var passed: [MeshEvent] = []
        for await event in mesh.incoming() { passed.append(event) }
        #expect(passed == events)
        await mesh.deliver(post, [bob.identity])
        #expect(recorder.delivered.value.map(\.1) == [[bob.identity]])
    }

    // MARK: - blobs
    //
    // | Peer                         | verb                 | expected                                      | test |
    // |------------------------------|----------------------|-----------------------------------------------|------|
    // | blocked                      | fetchBlob from them  | throws, the base client is never asked        | fetchingABlobFromABlockedPeerThrowsWithoutAsking |
    // | not blocked                  | fetchBlob from them  | the bytes                                     | fetchingABlobFromABlockedPeerThrowsWithoutAsking |
    // | blocked while the fetch runs | fetchBlob from them  | throws: the bytes are dropped                 | aBlobArrivingAfterTheBlockIsDropped |
    // | blocked                      | they ask me          | `.refused`, the provider is never asked       | aBlockedRequesterIsRefusedABlobWithoutAskingTheProvider |
    // | not blocked, or unidentified | they ask me          | the provider's answer                         | aBlockedRequesterIsRefusedABlobWithoutAskingTheProvider |
    // | blocked while the provider runs | they ask me       | `.refused`                                    | aRequesterBlockedWhileTheProviderRunsIsRefused |

    final class BlobRecorder: Sendable {
        let fetched = LockIsolated<[IdentityHash]>([])
        let provider = LockIsolated<(@Sendable (BlobID, RecordID, IdentityHash?) async -> BlobAnswer)?>(nil)
    }

    func blobBase(_ recorder: BlobRecorder, beforeBytes: @escaping @Sendable () async -> Void = {}) -> MeshClient {
        var client = MeshClient()
        client.fetchBlob = { _, _, peer, _, _ in
            recorder.fetched.withValue { $0.append(peer) }
            await beforeBytes()
            return Data([9, 9, 9])
        }
        client.serveBlobs = { provider in recorder.provider.setValue(provider) }
        return client
    }

    let blob = Data(repeating: 1, count: 32)
    let record = RecordID(unchecked: Data(repeating: 2, count: 32))

    @Test func fetchingABlobFromABlockedPeerThrowsWithoutAsking() async throws {
        let recorder = BlobRecorder()
        let mesh = blobBase(recorder).blocking(BlockedPeople([bob.identity]))
        await #expect(throws: BlockedPeerError(peer: bob.identity)) {
            try await mesh.fetchBlob(blob, record, bob.identity, 10) { _, _ in }
        }
        #expect(recorder.fetched.value.isEmpty)
        #expect(try await mesh.fetchBlob(blob, record, cal.identity, 10) { _, _ in } == Data([9, 9, 9]))
        #expect(recorder.fetched.value == [cal.identity])
    }

    @Test func aBlobArrivingAfterTheBlockIsDropped() async throws {
        let recorder = BlobRecorder()
        let blocked = BlockedPeople()
        let mesh = blobBase(recorder, beforeBytes: { blocked.set([self.bob.identity]) }).blocking(blocked)
        await #expect(throws: BlockedPeerError(peer: bob.identity)) {
            try await mesh.fetchBlob(blob, record, bob.identity, 10) { _, _ in }
        }
        #expect(recorder.fetched.value == [bob.identity])
    }

    @Test func aBlockedRequesterIsRefusedABlobWithoutAskingTheProvider() async throws {
        let recorder = BlobRecorder()
        let mesh = blobBase(recorder).blocking(BlockedPeople([bob.identity]))
        let asked = LockIsolated<[IdentityHash?]>([])
        await mesh.serveBlobs { _, _, requester in
            asked.withValue { $0.append(requester) }
            return .bytes(Data([5]))
        }
        let provider = try #require(recorder.provider.value)
        #expect(await provider(blob, record, bob.identity) == .refused)
        #expect(asked.value.isEmpty)
        #expect(await provider(blob, record, cal.identity) == .bytes(Data([5])))
        #expect(await provider(blob, record, nil) == .bytes(Data([5])))
        #expect(asked.value == [cal.identity, nil])
    }

    @Test func aRequesterBlockedWhileTheProviderRunsIsRefused() async throws {
        let recorder = BlobRecorder()
        let blocked = BlockedPeople()
        let mesh = blobBase(recorder).blocking(blocked)
        await mesh.serveBlobs { _, _, _ in
            blocked.set([self.bob.identity])
            return .bytes(Data([5]))
        }
        let provider = try #require(recorder.provider.value)
        #expect(await provider(blob, record, bob.identity) == .refused)
    }
}

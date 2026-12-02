import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
import SocialStore
import SocialMeshTestSupport
@testable import SocialFeatures

/// The fan-out guard of `docs/testing/outbox-scenarios.md`: one real `SyncFeature` with real SQLite
/// record and outbox stores on `InMemoryFabric`, publishing to 63 friends of whom 3 are offline.
@MainActor
@Suite struct OutboxFanOutTests {
    @Test func fanOutToSixtyThreeFriendsWithThreeOfflineLeavesExactlyThreeRows() async throws {
        let fabric = InMemoryFabric()
        fabric.offlinePackets = .lostUnlessResent
        let ada = Signer.ephemeral()
        let friends = (0..<63).map { _ in Signer.ephemeral().identity }
        let clients = friends.map { fabric.register($0) }
        let offline = Set(friends.prefix(3))
        for friend in offline { fabric.setOnline(friend, false) }
        let outbox = try OutboxStore.inMemory()
        let recordStore = try RecordStore.inMemory()
        let store = Store(initialState: SyncFeature.State(me: ada.identity, friends: Set(friends))) {
            SyncFeature()
        } withDependencies: {
            $0.meshClient = fabric.register(ada.identity)
            $0.recordStore = recordStore
            $0.outboxStore = outbox
            $0.continuousClock = TestClock()
            $0.date = .constant(Date(timeIntervalSince1970: 1_800_000_000))
        }
        store.send(.start)

        let post = try #require(RecordEnvelope(try ada.sign(PostBody(text: "To everyone"), kind: .post,
                                                            scope: .publicLog(ada.identity),
                                                            issuedAt: 1_799_999_000_000)))
        store.send(.publish(post))

        let settled = await poll(timeout: .seconds(10)) {
            ((try? await outbox.rows()) ?? []).count == 3 && fabric.proofCount == 60
        }
        #expect(settled)
        let rows = try await outbox.rows()
        #expect(rows.count == 3)
        #expect(Set(rows.map(\.recipient)) == offline)
        #expect(rows.allSatisfy { $0.record == post.id && $0.attempts == 0 }, "queued for a path, not yet on the air")
        _ = clients
    }
}

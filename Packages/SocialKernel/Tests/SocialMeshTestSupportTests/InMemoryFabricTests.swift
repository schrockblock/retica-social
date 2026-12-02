import Foundation
import Testing
import SocialKernel
import SocialMeshTestSupport

private struct Note: Codable, Equatable, Sendable { var text: String }

/// Collects a node's incoming events.
private final class Inbox: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [MeshEvent] = []
    var events: [MeshEvent] { lock.lock(); defer { lock.unlock() }; return _events }

    init(_ client: MeshClient) {
        let stream = client.incoming()
        Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                self.append(event)
            }
        }
    }

    private func append(_ event: MeshEvent) {
        lock.lock(); _events.append(event); lock.unlock()
    }
}

private func record(_ text: String, by signer: Signer) throws -> RecordEnvelope {
    let signed = try signer.sign(Note(text: text), kind: .post, scope: .publicLog(signer.identity), issuedAt: 1)
    return try #require(RecordEnvelope(signed))
}

@Suite struct InMemoryFabricTests {
    let fabric = InMemoryFabric()
    let ada = Signer.ephemeral()
    let bea = Signer.ephemeral()

    @Test func smallRecordArrivesInline() async throws {
        let sender = fabric.register(ada.identity)
        let receiver = Inbox(fabric.register(bea.identity))
        let small = try record("hi", by: ada)
        await sender.deliver(small, [bea.identity])
        #expect(await poll { receiver.events.contains(.recordReceived(small.bytes, from: ada.identity)) })
        #expect(fabric.deliveries(to: bea.identity) == 1)
    }

    @Test func oversizedRecordArrivesAsANudge() async throws {
        let sender = fabric.register(ada.identity)
        let receiver = Inbox(fabric.register(bea.identity))
        let big = try record(String(repeating: "x", count: 600), by: ada)
        #expect(!fabric.travelsInline(big))
        await sender.deliver(big, [bea.identity])
        let nudge = MeshEvent.nudged(scope: big.scope, record: big.id, kind: .post, from: ada.identity)
        #expect(await poll { receiver.events.contains(nudge) })
        #expect(!receiver.events.contains { if case .recordReceived = $0 { true } else { false } })
    }

    @Test func deliveryToAnOfflineNodeArrivesWhenItComesOnline() async throws {
        let sender = fabric.register(ada.identity)
        let receiver = Inbox(fabric.register(bea.identity))
        fabric.setOnline(bea.identity, false)
        let small = try record("while you were out", by: ada)
        await sender.deliver(small, [bea.identity])
        try await Task.sleep(for: .milliseconds(50))
        #expect(!receiver.events.contains(.recordReceived(small.bytes, from: ada.identity)))
        #expect(fabric.deliveries(to: bea.identity) == 0)

        fabric.setOnline(bea.identity, true)
        #expect(await poll { receiver.events.contains(.recordReceived(small.bytes, from: ada.identity)) })
        #expect(await poll { receiver.events.contains(.transportOnline) })
    }

    @Test func pullReachesTheResponderWithTheCallersIdentity() async throws {
        let asker = fabric.register(ada.identity)
        let server = fabric.register(bea.identity)
        let seen = LockedBox<IdentityHash?>(nil)
        await server.serve { _, requester in
            seen.set(requester)
            return SyncReply(records: [Data("r".utf8)])
        }
        let reply = try await asker.pull(SyncRequest(scope: .publicLog(bea.identity), have: [], since: 0), bea.identity)
        #expect(reply.records == [Data("r".utf8)])
        #expect(seen.get() == ada.identity)
        #expect(fabric.pulls(by: ada.identity) == 1)
    }

    @Test func pullFromAnOfflineNodeThrows() async throws {
        let asker = fabric.register(ada.identity)
        let server = fabric.register(bea.identity)
        await server.serve { _, _ in SyncReply(records: [Data("r".utf8)]) }
        fabric.setOnline(bea.identity, false)
        await #expect(throws: InMemoryFabric.Unreachable.self) {
            try await asker.pull(SyncRequest(scope: .publicLog(bea.identity), have: [], since: 0), bea.identity)
        }
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func set(_ new: T) { lock.lock(); value = new; lock.unlock() }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
}

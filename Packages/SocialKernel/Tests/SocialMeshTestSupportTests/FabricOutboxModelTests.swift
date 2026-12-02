import Foundation
import Testing
import SocialKernel
import SocialMeshTestSupport

/// The fabric's model of what the outbox scenarios rest on: proofs, the sender-memory path wait
/// (`lostUnlessResent`), packets lost in flight. A fault injector that injects nothing would make
/// every outbox scenario pass, so the injectors are tested here.

private struct Note: Codable, Equatable, Sendable { var text: String }

private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: [MeshEvent] = []
    var value: [MeshEvent] { lock.lock(); defer { lock.unlock() }; return _value }

    init(_ client: MeshClient) {
        let stream = client.incoming()
        Task { [weak self] in
            for await event in stream { self?.append(event) }
        }
    }

    private func append(_ event: MeshEvent) { lock.lock(); _value.append(event); lock.unlock() }

    func count(_ event: MeshEvent) -> Int { value.filter { $0 == event }.count }
}

private func note(_ text: String, by signer: Signer) throws -> RecordEnvelope {
    try #require(RecordEnvelope(try signer.sign(Note(text: text), kind: .post, scope: .publicLog(signer.identity), issuedAt: 1)))
}

@Suite struct FabricOutboxModelTests {
    let fabric = InMemoryFabric()
    let ada = Signer.ephemeral()
    let bea = Signer.ephemeral()

    @Test func aPacketHandedOverLiveIsProvedToTheSenderOnce() async throws {
        let sender = fabric.register(ada.identity)
        let adaEvents = Events(sender)
        let beaEvents = Events(fabric.register(bea.identity))
        let small = try note("hi", by: ada)
        await sender.deliver(small, [bea.identity])
        let proof = MeshEvent.delivered(record: small.id, to: bea.identity)
        #expect(await poll { adaEvents.count(proof) == 1 })
        #expect(beaEvents.count(.recordReceived(small.bytes, from: ada.identity)) == 1)
        #expect(fabric.packets(of: small.id, to: bea.identity) == 1)
        #expect(fabric.proofCount == 1)
    }

    @Test func aPacketHeldForTheRecipientLikeAHubIsNeverProved() async throws {
        let sender = fabric.register(ada.identity)
        let adaEvents = Events(sender)
        let beaEvents = Events(fabric.register(bea.identity))
        fabric.setOnline(bea.identity, false)
        let small = try note("held", by: ada)
        await sender.deliver(small, [bea.identity])
        fabric.setOnline(bea.identity, true)
        #expect(await poll { beaEvents.count(.recordReceived(small.bytes, from: ada.identity)) == 1 })
        try await Task.sleep(for: .milliseconds(50))
        #expect(adaEvents.count(.delivered(record: small.id, to: bea.identity)) == 0)
    }

    @Test func inThePathWaitAPacketGoesWhenTheRecipientReturnsAndIsProved() async throws {
        fabric.offlinePackets = .lostUnlessResent
        let sender = fabric.register(ada.identity)
        let adaEvents = Events(sender)
        let beaEvents = Events(fabric.register(bea.identity))
        fabric.setOnline(bea.identity, false)
        let small = try note("wait for me", by: ada)
        await sender.deliver(small, [bea.identity])
        #expect(fabric.waiting(from: ada.identity, to: bea.identity) == 1)
        #expect(fabric.packets(of: small.id, to: bea.identity) == 0, "not on the air while waiting")

        fabric.setOnline(bea.identity, true)
        #expect(await poll { beaEvents.count(.recordReceived(small.bytes, from: ada.identity)) == 1 })
        #expect(await poll { adaEvents.count(.delivered(record: small.id, to: bea.identity)) == 1 })
        #expect(fabric.waiting(from: ada.identity, to: bea.identity) == 0)
    }

    @Test func inThePathWaitTheSendersRelaunchLosesThePacket() async throws {
        fabric.offlinePackets = .lostUnlessResent
        let sender = fabric.register(ada.identity)
        let beaEvents = Events(fabric.register(bea.identity))
        fabric.setOnline(bea.identity, false)
        let small = try note("lost on quit", by: ada)
        await sender.deliver(small, [bea.identity])
        _ = fabric.register(ada.identity)
        #expect(fabric.waiting(from: ada.identity, to: bea.identity) == 0, "the new process holds nothing")
        fabric.setOnline(bea.identity, true)
        try await Task.sleep(for: .milliseconds(50))
        #expect(beaEvents.count(.recordReceived(small.bytes, from: ada.identity)) == 0)
        #expect(fabric.packets(of: small.id, to: bea.identity) == 0)
    }

    @Test func thePathWaitKeepsTheNewestFourPerRecipient() async throws {
        fabric.offlinePackets = .lostUnlessResent
        let sender = fabric.register(ada.identity)
        let beaEvents = Events(fabric.register(bea.identity))
        fabric.setOnline(bea.identity, false)
        let notes = try (0..<5).map { try note("n\($0)", by: ada) }
        for n in notes { await sender.deliver(n, [bea.identity]) }
        #expect(fabric.waiting(from: ada.identity, to: bea.identity) == MeshClient.pathlessQueueDepth)
        fabric.setOnline(bea.identity, true)
        #expect(await poll { notes.dropFirst().allSatisfy { beaEvents.count(.recordReceived($0.bytes, from: ada.identity)) == 1 } })
        #expect(beaEvents.count(.recordReceived(notes[0].bytes, from: ada.identity)) == 0)
    }

    @Test func aDroppedPacketIsOnTheAirButNeitherArrivesNorIsProved() async throws {
        let sender = fabric.register(ada.identity)
        let adaEvents = Events(sender)
        let beaEvents = Events(fabric.register(bea.identity))
        fabric.dropNextPackets(to: bea.identity)
        let lost = try note("lost", by: ada)
        let next = try note("next", by: ada)
        await sender.deliver(lost, [bea.identity])
        await sender.deliver(next, [bea.identity])
        #expect(await poll { beaEvents.count(.recordReceived(next.bytes, from: ada.identity)) == 1 })
        #expect(beaEvents.count(.recordReceived(lost.bytes, from: ada.identity)) == 0)
        #expect(adaEvents.count(.delivered(record: lost.id, to: bea.identity)) == 0)
        #expect(fabric.packets(of: lost.id, to: bea.identity) == 1)
    }
}

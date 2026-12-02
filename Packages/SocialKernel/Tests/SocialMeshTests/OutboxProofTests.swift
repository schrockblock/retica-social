import Foundation
import Testing
import ComposableArchitecture
import ReTiCA
import SocialKernel
@testable import SocialMesh

// Delivery proofs on the real stack (`docs/testing/outbox-scenarios.md`, "The real stack"): the
// shipping `MeshRuntime` / `MeshClient.live` over real ReTiCA endpoints joined through ReTiCA's
// relay in `MeshWorld` (only sockets and clocks are fakes). The recipient's `MeshRoot` proves each
// packet on our sync destination; the relay carries the proof back; the sender surfaces it as
// `MeshEvent.delivered(record:to:)`. That the event ends an outbox row is covered on the fabric
// (`OutboxScenarios`); this target does not link SocialFeatures.

private func record(by identity: Identity, text: String) -> RecordEnvelope {
    let author = IdentityHash(unchecked: identity.hash)
    let signed = try! Signer(identity).sign(ProfileBody(displayName: "Ada", bio: text), kind: .profile,
                                            scope: .publicLog(author), issuedAt: 1_790_000_000_000)
    return RecordEnvelope(signed)!
}

private extension EventLog {
    func proofs(of record: RecordID, to recipient: IdentityHash) -> Int {
        value.filter { $0 == .delivered(record: record, to: recipient) }.count
    }
    var allProofs: Int {
        value.filter { if case .delivered = $0 { return true } else { return false } }.count
    }
}

@Suite("Delivery proofs end to end", .serialized)
@MainActor
struct OutboxProofTests {

    @Test("a proof comes back through the relay for each recipient, once, naming the record")
    func aProofComesBackThroughTheRelayForEachRecipient() async {
        let world = MeshWorld()
        await world.startRelay()
        let a = world.phone("A"), b = world.phone("B"), c = world.phone("C")
        for phone in [a, b, c] { phone.start() }
        #expect(await world.advance(upTo: 30) { a.hasPath(to: b) && a.hasPath(to: c) })

        let sent = record(by: a.identity, text: "hello")
        await a.client.deliver(sent, [b.id, c.id])
        #expect(await world.advance(upTo: 20) {
            a.events.proofs(of: sent.id, to: b.id) == 1 && a.events.proofs(of: sent.id, to: c.id) == 1
        })
        await world.advance(seconds: 70)
        #expect(a.events.proofs(of: sent.id, to: b.id) == 1)
        #expect(a.events.proofs(of: sent.id, to: c.id) == 1)
        #expect(b.events.records.count == 1 && c.events.records.count == 1)
        #expect(b.events.allProofs == 0 && c.events.allProofs == 0, "recipients are told nothing")
        await world.shutDown()
    }

    @Test("a packet held while the recipient had no path is proved when the path wait sends it")
    func aPacketHeldForAPathIsProvedWhenItGoes() async {
        let world = MeshWorld()
        await world.startRelay()
        let a = world.phone("A"), b = world.phone("B")
        a.start()
        #expect(await world.advance(upTo: 10) { a.isOnline })

        let sent = record(by: a.identity, text: "early")
        await a.client.deliver(sent, [b.id])
        await world.advance(seconds: 3)
        #expect(a.events.allProofs == 0)

        b.start()
        #expect(await world.advance(upTo: 30) { a.events.proofs(of: sent.id, to: b.id) == 1 })
        await world.advance(seconds: 70)
        #expect(a.events.proofs(of: sent.id, to: b.id) == 1, "once")
        #expect(b.events.records.count == 1)
        await world.shutDown()
    }

    @Test("a stopped recipient proves nothing")
    func aStoppedRecipientProvesNothing() async {
        let world = MeshWorld()
        await world.startRelay()
        let a = world.phone("A"), b = world.phone("B")
        a.start(); b.start()
        #expect(await world.advance(upTo: 30) { a.hasPath(to: b) })
        b.stop()
        await world.advance(seconds: 2)

        let sent = record(by: a.identity, text: "into the void")
        await a.client.deliver(sent, [b.id])
        await world.advance(seconds: 90)
        #expect(a.events.allProofs == 0)
        #expect(b.events.records.isEmpty)
        await world.shutDown()
    }

    @Test("a receipt token names its record and recipient; any other token names nothing")
    func receiptTokenRoundTrip() {
        let id = RecordID(unchecked: Data(repeating: 7, count: RecordID.length))
        let peer = IdentityHash(unchecked: Data(repeating: 9, count: IdentityHash.length))
        let token = MeshRuntime.receiptToken(record: id, recipient: peer)
        let decoded = MeshRuntime.decodeReceiptToken(token)
        #expect(decoded?.record == id)
        #expect(decoded?.recipient == peer)
        #expect(MeshRuntime.decodeReceiptToken(token.dropLast()) == nil)
        #expect(MeshRuntime.decodeReceiptToken(Data(repeating: 1, count: 32)) == nil)
    }
}

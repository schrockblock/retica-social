import Foundation
import CryptoKit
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

/// Blobs over the fabric: the same outcomes the live client gives (`MeshWorldTests`, "blobs").
///
/// | The server's provider says | switch            | ceiling        | expected                                  | test |
/// |----------------------------|-------------------|----------------|-------------------------------------------|------|
/// | bytes                      | none              | exactly size   | the bytes; provider saw blob, record, me  | aBlobCrossesTheFabric |
/// | refused                    | none              | any            | .notHeld, nothing transferred             | aRefusalIsNotHeld |
/// | (no provider installed)    | none              | any            | .notHeld                                  | aRefusalIsNotHeld |
/// | busy                       | none              | any            | .busy, nothing transferred                | busyIsBusy |
/// | bytes                      | corruptBlobs      | exactly size   | .hashMismatch; the bytes were moved       | wrongBytesAreAHashMismatch |
/// | bytes                      | oversizeBlobs     | exactly size   | .tooLarge, nothing transferred            | anOfferAboveTheCeilingIsTooLargeAndNothingIsTransferred |
/// | bytes                      | none              | size - 1       | .tooLarge, nothing transferred            | anOfferAboveTheCeilingIsTooLargeAndNothingIsTransferred |
/// | bytes                      | none, server offline | any         | Unreachable, the provider is not asked    | aBlobFromAnOfflineNodeThrows |
/// | bytes, twice, two requesters | none            | exactly size   | counted per (server, requester)           | transfersAreCounted |
@Suite struct InMemoryFabricBlobTests {
    let fabric = InMemoryFabric()
    let ada = Signer.ephemeral().identity
    let bea = Signer.ephemeral().identity
    let cal = Signer.ephemeral().identity
    let record = RecordID(unchecked: Data(repeating: 7, count: 32))
    let photo = Data((0..<2_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    var blob: BlobID { Data(SHA256.hash(data: photo)) }

    /// `server` serves `photo` for (`blob`, `record`) and refuses anything else.
    private func serve(_ server: MeshClient, seen: LockedBox<[IdentityHash?]> = LockedBox([])) async {
        let (photo, blob, record) = (photo, blob, record)
        await server.serveBlobs { asked, about, requester in
            seen.set(seen.get() + [requester])
            return asked == blob && about == record ? .bytes(photo) : .refused
        }
    }

    @Test func aBlobCrossesTheFabric() async throws {
        let asker = fabric.register(ada)
        let seen = LockedBox<[IdentityHash?]>([])
        await serve(fabric.register(bea), seen: seen)
        let progress = LockedBox<[Int]>([])
        let got = try await asker.fetchBlob(blob, record, bea, photo.count) { done, total in
            progress.set(progress.get() + [done, total])
        }
        #expect(got == photo)
        #expect(seen.get() == [ada], "the provider sees who asks")
        #expect(progress.get() == [photo.count, photo.count])
        #expect(fabric.blobServersAsked(by: ada, for: blob) == [bea])
    }

    @Test func aRefusalIsNotHeld() async throws {
        let asker = fabric.register(ada)
        await serve(fabric.register(bea))
        _ = fabric.register(cal)   // no provider installed
        let other = RecordID(unchecked: Data(repeating: 8, count: 32))
        await #expect(throws: BlobFetchError.notHeld) {
            try await asker.fetchBlob(blob, other, bea, photo.count) { _, _ in }
        }
        await #expect(throws: BlobFetchError.notHeld) {
            try await asker.fetchBlob(blob, record, cal, photo.count) { _, _ in }
        }
        #expect(fabric.blobTransfers(from: bea) == 0)
        #expect(fabric.blobBytes(to: ada) == 0)
    }

    @Test func busyIsBusy() async throws {
        let asker = fabric.register(ada)
        let server = fabric.register(bea)
        await server.serveBlobs { _, _, _ in .busy }
        await #expect(throws: BlobFetchError.busy) {
            try await asker.fetchBlob(blob, record, bea, photo.count) { _, _ in }
        }
        #expect(fabric.blobTransfers(from: bea) == 0)
    }

    @Test func wrongBytesAreAHashMismatch() async throws {
        let asker = fabric.register(ada)
        await serve(fabric.register(bea))
        fabric.corruptBlobs(from: bea)
        await #expect(throws: BlobFetchError.hashMismatch) {
            try await asker.fetchBlob(blob, record, bea, photo.count) { _, _ in }
        }
        // The wrong bytes did cross: they cost what the right ones would have.
        #expect(fabric.blobBytes(to: ada, from: bea) == photo.count)
        // Switched off, the same server serves the real bytes again.
        fabric.corruptBlobs(from: bea, false)
        #expect(try await asker.fetchBlob(blob, record, bea, photo.count) { _, _ in } == photo)
    }

    @Test func anOfferAboveTheCeilingIsTooLargeAndNothingIsTransferred() async throws {
        let asker = fabric.register(ada)
        await serve(fabric.register(bea))
        // One byte under the blob's size: refused at the offer.
        await #expect(throws: BlobFetchError.tooLarge) {
            try await asker.fetchBlob(blob, record, bea, photo.count - 1) { _, _ in }
        }
        // A server that pads what it sends past the signed size.
        fabric.oversizeBlobs(from: bea)
        await #expect(throws: BlobFetchError.tooLarge) {
            try await asker.fetchBlob(blob, record, bea, photo.count) { _, _ in }
        }
        #expect(fabric.blobTransfers(from: bea) == 0)
        #expect(fabric.blobBytes(to: ada) == 0)
        // Exactly at the ceiling, from an honest server, it arrives.
        fabric.oversizeBlobs(from: bea, false)
        #expect(try await asker.fetchBlob(blob, record, bea, photo.count) { _, _ in } == photo)
    }

    @Test func aBlobFromAnOfflineNodeThrows() async throws {
        let asker = fabric.register(ada)
        let seen = LockedBox<[IdentityHash?]>([])
        await serve(fabric.register(bea), seen: seen)
        fabric.setOnline(bea, false)
        await #expect(throws: InMemoryFabric.Unreachable.self) {
            try await asker.fetchBlob(blob, record, bea, photo.count) { _, _ in }
        }
        #expect(seen.get().isEmpty, "an offline server is never asked")
        fabric.setOnline(bea, true)
        fabric.setOnline(ada, false)
        await #expect(throws: InMemoryFabric.Unreachable.self) {
            try await asker.fetchBlob(blob, record, bea, photo.count) { _, _ in }
        }
        #expect(fabric.blobRequests.isEmpty)
    }

    @Test func transfersAreCounted() async throws {
        let first = fabric.register(ada)
        let second = fabric.register(cal)
        await serve(fabric.register(bea))
        _ = try await first.fetchBlob(blob, record, bea, photo.count) { _, _ in }
        _ = try await first.fetchBlob(blob, record, bea, photo.count) { _, _ in }
        _ = try await second.fetchBlob(blob, record, bea, photo.count) { _, _ in }
        #expect(fabric.blobTransfers(from: bea) == 3)
        #expect(fabric.blobTransfers(from: bea, to: ada) == 2)
        #expect(fabric.blobTransfers(from: bea, to: cal) == 1)
        #expect(fabric.blobTransfers(from: ada) == 0)
        #expect(fabric.blobBytes(to: ada) == 2 * photo.count)
        #expect(fabric.blobBytes(to: cal, from: bea) == photo.count)
        #expect(fabric.blobBytes(to: cal, from: ada) == 0)
        #expect(fabric.blobRequests.map(\.requester) == [ada, ada, cal])
        #expect(fabric.peakBlobServing(bea) == 1)
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func set(_ new: T) { lock.lock(); value = new; lock.unlock() }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
}

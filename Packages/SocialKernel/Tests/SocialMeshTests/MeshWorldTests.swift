import Foundation
import CryptoKit
import Testing
import ComposableArchitecture
import ReTiCA
import SocialKernel
import SocialNotify
@testable import SocialMesh

// Promises at the MeshRoot layer, over real ReTiCA endpoints joined through a relay (`MeshWorld`):
//  P1 "A packet I send to a friend arrives on their phone, once, and on no one else's."
//  P2 "When I pull from a friend, they see who I am (only if I identified), I get their answer, and
//      if they are unreachable I am told within the timeout and nothing is left open."
//
// Matrix (rows are the boundaries the code has; "none" cells say why):
//
// | Promise | recipient path state when sent        | queued count | identified | expected                         | test |
// |---------|----------------------------------------|--------------|------------|----------------------------------|------|
// | P1      | path learned (announce propagated)     | 0            | n/a (packets carry no identity) | one copy        | packetArrivesOnce |
// | P1      | no path (recipient not yet online)     | 1            | n/a        | queued, one copy after it announces | packetSentBeforeAnyPath |
// | P1      | no path                                | 4 (= cap)    | n/a        | all 4, in order                  | queueCap(4) |
// | P1      | no path                                | 5 (cap + 1)  | n/a        | newest 4, in order; oldest lost  | queueCap(5) |
// | P1      | third node on the same relay           | any          | n/a        | nothing                          | bystanderSeesNothing |
// | P1      | path learned, interface since dropped  | -            | -          | none: covered by MeshRootTests.packetOnDownInterfaceQueues; the harness has no fault injection yet |
// | P2      | path learned                           | n/a          | yes        | requester = my hash, body back, link closed both sides | identifiedPull |
// | P2      | path learned                           | n/a          | no         | requester nil, body back         | unidentifiedPull |
// | P2      | never reachable                        | n/a          | yes        | .timeout at the timeout, no link, nothing awaited | unreachablePull |
// | P2      | reachable only after I gave up         | n/a          | yes        | no link ever opens               | unreachablePull (second half) |
// | P2      | reachable, link fails mid-handshake    | -            | -          | none: needs a fault injector in MeshWorld (Task 2) |
// | P2      | request on a path we do not serve      | -            | -          | none here: unit-tested (MeshRootTests.requestOnUnknownLinkIsDropped covers the link gate only); add in Task 2 |
//
// Cost guards paired with the "it arrives" rows: exactly one copy (no duplicate sends after the
// flush), and an unreachable pull holds nothing (no awaited open, no parked open, no link).

@MainActor
private func startedWorld(_ names: [String]) async -> (MeshWorld, [MeshNode]) {
    let world = MeshWorld()
    await world.startRelay()
    let nodes = names.map { world.node($0, displayName: $0) }
    for node in nodes { node.start() }
    return (world, nodes)
}

@Suite("MeshWorld: MeshRoot end to end", .serialized)
@MainActor
struct MeshWorldTests {

    // MARK: P1 packets

    @Test("a packet to a peer whose announce has propagated arrives once, with the same plaintext")
    func packetArrivesOnce() async {
        let (world, nodes) = await startedWorld(["A", "B"])
        let (a, b) = (nodes[0], nodes[1])
        #expect(await world.advance(upTo: 30) { a.hasPath(to: b) }, "B's announce reaches A through the relay")
        #expect(a.delegates.reachable.contains(b.id))

        a.send(Data("hello B".utf8), to: b)
        #expect(await world.advance(upTo: 10) { !b.delegates.packets.isEmpty })
        await world.advance(seconds: 10)
        #expect(b.delegates.packets == [Data("hello B".utf8)], "exactly one copy")
        #expect(a.delegates.packets.isEmpty)
        await world.shutDown()
    }

    @Test("a packet sent before the peer was ever online is queued, then delivered once after it announces")
    func packetSentBeforeAnyPath() async {
        let world = MeshWorld()
        await world.startRelay()
        let a = world.node("A"); let b = world.node("B")
        a.start()
        #expect(await world.advance(upTo: 10) { a.isOnline })

        a.send(Data("early".utf8), to: b)
        await world.advance(seconds: 2)
        #expect(a.store.state.pendingByDestination[MeshRoot.syncDestination(for: b.id)] == [Data("early".utf8)])

        b.start()
        #expect(await world.advance(upTo: 30) { !b.delegates.packets.isEmpty })
        await world.advance(seconds: 10)
        #expect(b.delegates.packets == [Data("early".utf8)])
        #expect(a.store.state.pendingByDestination.isEmpty)
        // Cost guard: A's announce, its one path request, the packet (one frame of slack). A
        // retry loop asking for the path again and again would show here.
        #expect(world.framesCarried(for: a).up <= 4, "A wrote \(world.framesCarried(for: a).up) frames")
        await world.shutDown()
    }

    @Test("the pathless queue keeps the newest 4, in order", arguments: [4, 5])
    func queueCap(sent: Int) async {
        let world = MeshWorld()
        await world.startRelay()
        let a = world.node("A"); let b = world.node("B")
        a.start()
        #expect(await world.advance(upTo: 10) { a.isOnline })

        let packets = (0..<sent).map { Data("p\($0)".utf8) }
        for packet in packets { a.send(packet, to: b) }
        b.start()
        #expect(await world.advance(upTo: 30) { b.delegates.packets.count >= min(sent, 4) })
        await world.advance(seconds: 10)
        #expect(b.delegates.packets == Array(packets.suffix(4)))
        await world.shutDown()
    }

    @Test("a third node on the same relay sees no packet addressed to someone else")
    func bystanderSeesNothing() async {
        let (world, nodes) = await startedWorld(["A", "B", "C"])
        let (a, b, c) = (nodes[0], nodes[1], nodes[2])
        #expect(await world.advance(upTo: 30) { a.hasPath(to: b) })

        // B may not have heard A's announce (the three connect together, and a relay rebroadcasts an
        // announce only to the interfaces it has at that moment): its packet then waits for the path
        // it asks the relay for. Either way it must arrive.
        a.send(Data("for B".utf8), to: b)
        b.send(Data("for A".utf8), to: a)
        #expect(await world.advance(upTo: 30) { !a.delegates.packets.isEmpty && !b.delegates.packets.isEmpty })
        await world.advance(seconds: 10)
        #expect(b.delegates.packets == [Data("for B".utf8)])
        #expect(a.delegates.packets == [Data("for A".utf8)])
        #expect(c.delegates.packets.isEmpty)
        #expect(Set(c.delegates.reachable).isSubset(of: [a.id, b.id]), "only phones are peers")
        await world.shutDown()
    }

    // MARK: P2 pulls

    @Test("an identified pull: the server sees my identity hash, I get its answer, and the link is closed on both sides")
    func identifiedPull() async throws {
        let (world, nodes) = await startedWorld(["A", "B"])
        let (a, b) = (nodes[0], nodes[1])
        #expect(await world.advance(upTo: 30) { a.hasPath(to: b) })
        b.responder = { _, body, requester in
            requester == nil ? nil : Data("answer to ".utf8) + body
        }

        let outcome = LockIsolated<Result<Data, any Error>?>(nil)
        let task = Task { @MainActor in
            do { let data = try await a.request(body: Data("have:[]".utf8), to: b); outcome.setValue(.success(data)) }
            catch { outcome.setValue(.failure(error)) }
        }
        #expect(await world.advance(upTo: 30) { outcome.value != nil })
        await task.value

        #expect(try outcome.value?.get() == Data("answer to have:[]".utf8))
        #expect(b.delegates.requests.map(\.path) == [SocialConfig.syncRequestPath])
        #expect(b.delegates.requests.first?.requester == a.id)
        #expect(b.delegates.requests.first?.body == Data("have:[]".utf8))
        #expect(await world.advance(upTo: 10) { a.openLinks == 0 && b.openLinks == 0 }, "the pull's link is closed")
        #expect(a.requests.correlator.pendingCount == 0)
        await world.shutDown()
    }

    @Test("an unidentified pull is served with no requester")
    func unidentifiedPull() async throws {
        let (world, nodes) = await startedWorld(["A", "B"])
        let (a, b) = (nodes[0], nodes[1])
        #expect(await world.advance(upTo: 30) { a.hasPath(to: b) })
        b.responder = { _, _, requester in Data((requester == nil ? "public" : "private").utf8) }

        let outcome = LockIsolated<Result<Data, any Error>?>(nil)
        let task = Task { @MainActor in
            do { let data = try await a.request(body: Data([1]), to: b, identify: false); outcome.setValue(.success(data)) }
            catch { outcome.setValue(.failure(error)) }
        }
        #expect(await world.advance(upTo: 30) { outcome.value != nil })
        await task.value

        #expect(try outcome.value?.get() == Data("public".utf8))
        #expect(b.delegates.requests.count == 1)
        #expect(b.delegates.requests.first?.requester == nil)
        await world.shutDown()
    }

    @Test("a pull to a peer that never comes online fails with .timeout at the timeout and leaves no link; when it does come online later, no link opens")
    func unreachablePull() async {
        let world = MeshWorld()
        await world.startRelay()
        let a = world.node("A"); let b = world.node("B")
        a.start()
        #expect(await world.advance(upTo: 10) { a.isOnline })

        let started = world.elapsed
        let outcome = LockIsolated<Result<Data, any Error>?>(nil)
        let task = Task { @MainActor in
            do { let data = try await a.request(body: Data([1]), to: b, timeout: 20); outcome.setValue(.success(data)) }
            catch { outcome.setValue(.failure(error)) }
        }
        #expect(await world.advance(upTo: 40) { outcome.value != nil })
        await task.value
        let took = world.elapsed - started

        guard case let .failure(error)? = outcome.value else {
            Issue.record("the pull did not fail: \(String(describing: outcome.value))")
            return
        }
        #expect(error as? MeshLinkError == .timeout)
        #expect(took >= .seconds(20) && took <= .seconds(21), "fails at the timeout, not before or long after (took \(took))")
        #expect(a.openLinks == 0)
        #expect(a.store.state.awaitedLinks.isEmpty)
        #expect(a.store.state.parkedLinkOpens.isEmpty)
        #expect(a.requests.correlator.pendingCount == 0)

        // B turns up after A gave up: its path arrives, and nothing opens a link for the dead pull.
        b.start()
        #expect(await world.advance(upTo: 30) { a.hasPath(to: b) })
        await world.advance(seconds: 10)
        #expect(a.openLinks == 0)
        #expect(b.openLinks == 0)
        await world.shutDown()
    }
}

// MARK: - Blobs
//
// Promise: "A photo I ask a friend's phone for arrives whole and is the photo; if they will not or
// cannot give it I am told which, at once; and nobody can hand me more than was signed for."
//
// Phones here run the shipping `MeshRuntime` behind `MeshClient.live` (only sockets and clocks are
// fakes), joined through the simulated relay.
//
// | The server                         | blob size | ceiling (maxBytes) | identified | expected                                             | test |
// |------------------------------------|-----------|--------------------|------------|------------------------------------------------------|------|
// | holds it                           | 5,000     | 5,000 (= size)     | yes        | the bytes; provider saw (blob, record, me); links closed both sides | aBlobCrossesALink |
// | refuses                            | any       | any                | yes        | .notHeld, no Resource                                | aRefusalIsNotHeld |
// | has no provider                    | any       | any                | yes        | .notHeld                                             | aRefusalIsNotHeld |
// | provider says busy                 | any       | any                | yes        | .busy                                                | busyIsBusy |
// | all its sends are taken (max 0)    | any       | any                | yes        | .busy, the provider is not asked                     | busyIsBusy |
// | sends other bytes of the same size | 5,000     | 5,000              | yes        | .hashMismatch                                        | wrongBytesAreAHashMismatch |
// | offers 100,000                     | 100,000   | 99,999 (size - 1)  | yes        | .tooLarge at the offer; almost nothing carried       | anOfferAboveTheCeilingIsTooLargeAndNothingIsTransferred |
// | offers 1,000, sends 3,000          | 3,000     | 1,000              | yes        | .tooLarge                                            | moreBytesThanOfferedAreTooLarge |
// | holds it                           | 900,000   | 900,000            | yes        | the bytes, whole; progress reached the size          | aNineHundredKilobyteBlobArrivesWhole |
// | holds it                           | 5,000     | 5,000              | no         | the bytes; provider saw requester nil                | anUnidentifiedRequesterIsReportedAsNil |
// | never online                       | -         | -                  | -          | none here: the link phase is the pull's (`unreachablePull`, `MeshClientLiveTests.unreachablePullThrows`) |
// | drops mid-transfer                 | -         | -                  | -          | none: the world has no fault injector; the no-progress timeout is Nbhd's code, copied |
// | a blob over 1 MiB (two segments)   | -         | -                  | -          | none: the largest tier is 1,000,000 bytes, under ReTiCA's 1,048,575-byte segment |
//
// Cost guards: a refused or oversize offer carries no Resource (frames counted); every fetch leaves
// no link, no waiter and no reserved send behind.
//
// NOT MODELLED (a pass here says nothing about these): transfer time and bandwidth (frames arrive at
// once), a Resource failing part-way, rnsd as the relay, two requesters racing for the last send slot.

private func photoBytes(_ count: Int, seed: UInt64 = 1) -> Data {
    var state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
    return Data((0..<count).map { _ in
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return UInt8(truncatingIfNeeded: state >> 24)
    })
}

/// Run `body` while the world's time advances (up to `seconds`); its outcome, or nil if it never ended.
@MainActor
private func blobOutcome<T: Sendable>(in world: MeshWorld, upTo seconds: Int,
                                      _ body: @escaping @MainActor @Sendable () async throws -> T) async -> Result<T, any Error>? {
    let result = LockIsolated<Result<T, any Error>?>(nil)
    let task = Task { @MainActor in
        do {
            let value = try await body()
            result.setValue(.success(value))
        } catch {
            result.setValue(.failure(error))
        }
    }
    await world.advance(upTo: seconds) { result.value != nil }
    if result.value == nil { task.cancel() }
    await task.value
    return result.value
}

private func failure<T>(_ outcome: Result<T, any Error>?) -> BlobFetchError? {
    guard case let .failure(error)? = outcome else { return nil }
    return error as? BlobFetchError
}

@Suite("MeshWorld: blobs over a link", .serialized)
@MainActor
struct MeshWorldBlobTests {
    let record = RecordID(unchecked: Data(repeating: 9, count: 32))

    private func startedPhones(serverSends: Int = MediaLimits.standard.maxServing) async -> (MeshWorld, LivePhone, LivePhone) {
        let world = MeshWorld()
        await world.startRelay()
        let a = world.phone("A")
        let b = world.phone("B", maxBlobSends: serverSends)
        a.start(); b.start()
        #expect(await world.advance(upTo: 30) { a.hasPath(to: b) }, "B's announce reaches A")
        return (world, a, b)
    }

    /// Nothing of a finished fetch is left on either phone.
    private func expectNothingLeft(_ world: MeshWorld, _ a: LivePhone, _ b: LivePhone) async {
        #expect(await world.advance(upTo: 10) { a.runtime.openLinkCount == 0 && b.runtime.openLinkCount == 0 },
                "the fetch's link is closed on both sides")
        #expect(a.runtime.requests.correlator.pendingCount == 0)
        #expect(a.runtime.blobReceiver.pendingCount == 0)
        #expect(b.runtime.blobSends.count == 0, "the send slot is released")
    }

    @Test("a blob crosses a link: the bytes arrive, the server saw which blob, which record and who asked, and nothing is left open")
    func aBlobCrossesALink() async throws {
        let (world, a, b) = await startedPhones()
        let photo = photoBytes(5_000)
        let blob = Data(SHA256.hash(data: photo))
        let seen = LockIsolated<[(Data, RecordID, IdentityHash?)]>([])
        await b.client.serveBlobs { asked, about, requester in
            seen.withValue { $0.append((asked, about, requester)) }
            return .bytes(photo)
        }
        let progress = LockIsolated<[(Int, Int)]>([])
        let (client, peer, record) = (a.client, b.id, record)
        let fetched = await blobOutcome(in: world, upTo: 60) {
            try await client.fetchBlob(blob, record, peer, photo.count) { done, total in
                progress.withValue { $0.append((done, total)) }
            }
        }
        #expect(try fetched?.get() == photo)
        #expect(seen.value.count == 1)
        #expect(seen.value.first?.0 == blob)
        #expect(seen.value.first?.1 == record)
        #expect(seen.value.first?.2 == a.id)
        #expect(progress.value.last?.0 == photo.count)
        #expect(progress.value.last?.1 == photo.count)
        #expect(progress.value.allSatisfy { $0.0 <= $0.1 && $0.1 == photo.count })
        await expectNothingLeft(world, a, b)
        await world.shutDown()
    }

    @Test("a refusal, and a phone that serves no blobs at all, are both .notHeld, with no Resource sent")
    func aRefusalIsNotHeld() async throws {
        let (world, a, b) = await startedPhones()
        let blob = Data(SHA256.hash(data: photoBytes(5_000)))
        let (client, peer, record) = (a.client, b.id, record)

        // No provider installed.
        let before = world.framesCarried(for: a).down
        let unserved = await blobOutcome(in: world, upTo: 60) {
            try await client.fetchBlob(blob, record, peer, 5_000) { _, _ in }
        }
        #expect(failure(unserved) == .notHeld)

        await b.client.serveBlobs { _, _, _ in .refused }
        let refused = await blobOutcome(in: world, upTo: 60) {
            try await client.fetchBlob(blob, record, peer, 5_000) { _, _ in }
        }
        #expect(failure(refused) == .notHeld)
        // Cost guard: two link handshakes and two one-packet replies, nothing like 5,000 bytes.
        #expect(world.framesCarried(for: a).down - before <= 12,
                "A received \(world.framesCarried(for: a).down - before) frames")
        await expectNothingLeft(world, a, b)
        await world.shutDown()
    }

    @Test("busy from the provider is .busy; a phone whose sends are all taken answers .busy without asking its provider")
    func busyIsBusy() async throws {
        let (world, a, b) = await startedPhones()
        let blob = Data(SHA256.hash(data: photoBytes(5_000)))
        await b.client.serveBlobs { _, _, _ in .busy }
        let (client, peer, record) = (a.client, b.id, record)
        let busy = await blobOutcome(in: world, upTo: 60) {
            try await client.fetchBlob(blob, record, peer, 5_000) { _, _ in }
        }
        #expect(failure(busy) == .busy)
        await expectNothingLeft(world, a, b)
        await world.shutDown()

        // A server with no send slot at all.
        let (world2, a2, b2) = await startedPhones(serverSends: 0)
        let asked = LockIsolated(0)
        let photo = photoBytes(5_000)
        await b2.client.serveBlobs { _, _, _ in
            asked.withValue { $0 += 1 }
            return .bytes(photo)
        }
        let (client2, peer2) = (a2.client, b2.id)
        let full = await blobOutcome(in: world2, upTo: 60) {
            try await client2.fetchBlob(blob, record, peer2, 5_000) { _, _ in }
        }
        #expect(failure(full) == .busy)
        #expect(asked.value == 0)
        await world2.shutDown()
    }

    @Test("bytes that are not the blob are a .hashMismatch")
    func wrongBytesAreAHashMismatch() async throws {
        let (world, a, b) = await startedPhones()
        let photo = photoBytes(5_000, seed: 1)
        let other = photoBytes(5_000, seed: 2)
        let blob = Data(SHA256.hash(data: photo))
        await b.client.serveBlobs { _, _, _ in .bytes(other) }
        let (client, peer, record) = (a.client, b.id, record)
        let fetched = await blobOutcome(in: world, upTo: 60) {
            try await client.fetchBlob(blob, record, peer, photo.count) { _, _ in }
        }
        #expect(failure(fetched) == .hashMismatch)
        await expectNothingLeft(world, a, b)
        await world.shutDown()
    }

    @Test("an offer one byte above the ceiling is .tooLarge at once, and the blob is not carried")
    func anOfferAboveTheCeilingIsTooLargeAndNothingIsTransferred() async throws {
        let (world, a, b) = await startedPhones()
        let photo = photoBytes(100_000)
        let blob = Data(SHA256.hash(data: photo))
        await b.client.serveBlobs { _, _, _ in .bytes(photo) }
        let (client, peer, record) = (a.client, b.id, record)
        let before = world.framesCarried(for: a).down
        let received = LockIsolated(0)
        let fetched = await blobOutcome(in: world, upTo: 60) {
            try await client.fetchBlob(blob, record, peer, photo.count - 1) { done, _ in
                received.withValue { $0 = max($0, done) }
            }
        }
        #expect(failure(fetched) == .tooLarge)
        #expect(received.value == 0, "no progress was ever reported")
        await world.advance(seconds: 5)
        // 100,000 bytes are over 200 frames. The requester closes the link on the offer; what the
        // server had already put on the wire by then is all that arrives.
        let carried = world.framesCarried(for: a).down - before
        #expect(carried <= 20, "A received \(carried) frames")
        await expectNothingLeft(world, a, b)
        await world.shutDown()
    }

    @Test("a server that offers 1,000 bytes and then sends 3,000 is .tooLarge")
    func moreBytesThanOfferedAreTooLarge() async throws {
        // The server is a bare MeshRoot driven by hand, because the shipping runtime cannot lie.
        let world = MeshWorld()
        await world.startRelay()
        let a = world.phone("A")
        let b = world.node("B")
        a.start(); b.start()
        #expect(await world.advance(upTo: 30) { a.runtime.hasPath(to: b.id) })
        let padded = photoBytes(3_000)
        let blob = Data(SHA256.hash(data: padded))
        let result = LockIsolated<Result<Data, any Error>?>(nil)
        let (client, peer, record) = (a.client, b.id, record)
        let task = Task { @MainActor in
            do {
                let bytes = try await client.fetchBlob(blob, record, peer, 1_000) { _, _ in }
                result.setValue(.success(bytes))
            } catch {
                result.setValue(.failure(error))
            }
        }
        #expect(await world.advance(upTo: 30) { !b.delegates.blobRequests.isEmpty })
        let request = try #require(b.delegates.blobRequests.first)
        #expect(request.blob == blob)
        #expect(request.record == record)
        #expect(request.requester == a.id)
        b.store.send(.sendBlobReply(linkID: request.linkID, requestID: request.requestID, value: 1_000))
        b.store.send(.sendResource(linkID: request.linkID, data: padded))
        #expect(await world.advance(upTo: 60) { result.value != nil })
        await task.value
        #expect(failure(result.value) == .tooLarge)
        await world.shutDown()
    }

    @Test("a 900,000-byte blob arrives whole")
    func aNineHundredKilobyteBlobArrivesWhole() async throws {
        let (world, a, b) = await startedPhones()
        let photo = photoBytes(900_000)
        let blob = Data(SHA256.hash(data: photo))
        await b.client.serveBlobs { _, _, _ in .bytes(photo) }
        let last = LockIsolated<(Int, Int)>((0, 0))
        let (client, peer, record) = (a.client, b.id, record)
        let fetched = await blobOutcome(in: world, upTo: 600) {
            try await client.fetchBlob(blob, record, peer, photo.count) { done, total in
                last.setValue((done, total))
            }
        }
        let bytes = try #require(try fetched?.get())
        #expect(bytes.count == 900_000)
        #expect(bytes == photo)
        #expect(last.value.0 == 900_000)
        #expect(last.value.1 == 900_000)
        await expectNothingLeft(world, a, b)
        await world.shutDown()
    }

    @Test("a requester that does not identify is reported to the provider as nil")
    func anUnidentifiedRequesterIsReportedAsNil() async throws {
        let (world, a, b) = await startedPhones()
        let photo = photoBytes(5_000)
        let blob = Data(SHA256.hash(data: photo))
        let seen = LockIsolated<[IdentityHash?]>([])
        await b.client.serveBlobs { _, _, requester in
            seen.withValue { $0.append(requester) }
            return .bytes(photo)
        }
        let (runtime, peer, record) = (a.runtime, b.id, record)
        let anonymous = await blobOutcome(in: world, upTo: 60) {
            try await runtime.fetchBlob(blob, record: record, from: peer, maxBytes: photo.count, identify: false)
        }
        #expect(try anonymous?.get() == photo)
        let identified = await blobOutcome(in: world, upTo: 60) {
            try await runtime.fetchBlob(blob, record: record, from: peer, maxBytes: photo.count)
        }
        #expect(try identified?.get() == photo)
        #expect(seen.value == [nil, a.id])
        await world.shutDown()
    }

    @Test("the send ledger: one send per link, at most the limit at once, and a released slot is free again")
    func theSendLedgerHoldsItsLimit() {
        let ledger = BlobSendLedger(maxSends: 2)
        let (one, two, three) = (Data([1]), Data([2]), Data([3]))
        #expect(ledger.reserve(one))
        #expect(!ledger.reserve(one), "a link already sending is busy")
        #expect(ledger.reserve(two))
        #expect(!ledger.reserve(three), "the third send at once is refused")
        ledger.release(one)
        #expect(ledger.reserve(three))
        #expect(ledger.count == 2)
        ledger.releaseAll()
        #expect(ledger.count == 0)
    }

    @Test("the reply decodes to a size only at 2 or above and within the ceiling")
    func theReplyBoundaries() throws {
        #expect(throws: BlobFetchError.notHeld) { try BlobWire.size(offeredIn: BlobWire.encodeReply(0), maxBytes: 10) }
        #expect(throws: BlobFetchError.busy) { try BlobWire.size(offeredIn: BlobWire.encodeReply(1), maxBytes: 10) }
        #expect(try BlobWire.size(offeredIn: BlobWire.encodeReply(2), maxBytes: 10) == 2)
        #expect(try BlobWire.size(offeredIn: BlobWire.encodeReply(10), maxBytes: 10) == 10)
        #expect(throws: BlobFetchError.tooLarge) { try BlobWire.size(offeredIn: BlobWire.encodeReply(11), maxBytes: 10) }
        #expect(throws: BlobFetchError.notHeld) { try BlobWire.size(offeredIn: Data([0xC0]), maxBytes: 10) }
        // The request round-trips, and anything else is not a request.
        let blob = Data(repeating: 3, count: 32)
        let decoded = try #require(BlobWire.decodeRequest(BlobWire.encodeRequest(blob: blob, record: record)))
        #expect(decoded.blob == blob)
        #expect(decoded.record == record)
        #expect(BlobWire.decodeRequest(MsgPack.encode(.bin(blob))) == nil)
        #expect(BlobWire.decodeRequest(MsgPack.encode(.array([.bin(Data(repeating: 3, count: 31)), .bin(record.bytes)]))) == nil)
    }
}

import Foundation
import Testing
import ComposableArchitecture
import ReTiCA
import SocialKernel
import SocialNotify
@testable import SocialMesh

// Promises of `MeshClient.live` (the shipping `MeshRuntime` over real ReTiCA endpoints, joined
// through a real relay in `MeshWorld`; only sockets and clocks are fakes):
//  L1 "A record I send to a friend reaches their phone, once, intact (it verifies), and only theirs."
//  L2 "A record too big for one packet still reaches them: they are nudged, they pull, they get it,
//      and I see who pulled."
//  L3 "A pull from someone unreachable fails within the timeout and leaves nothing open."
//  L4 "Going to the background and back does not stop delivery."
//
// Matrix (rows are the boundaries the code has; "none" cells say why):
//
// | Promise | record size          | recipient path when sent      | sender key known to recipient by | expected                                   | test |
// |---------|----------------------|-------------------------------|----------------------------------|--------------------------------------------|------|
// | L1      | fits (inline)        | learned                       | n/a (inline is self-certifying)  | .recordReceived once, verifies; 1 frame up | smallRecordArrivesInline |
// | L1      | fits                 | none (recipient never online) | n/a                              | queued; arrives once after it announces    | pathlessDeliveryArrivesAfterAnnounce |
// | L1      | fits                 | learned, recipient = me       | n/a                              | nothing sent                               | smallRecordArrivesInline (self in the list) |
// | L1      | over 383 B (nudge)   | learned                       | keyFor (a friend)                | .nudged(scope, id, kind, sender)           | oversizedRecordNudgesThenPulls |
// | L1      | over 383 B           | learned                       | announce only (keyFor nil)       | .nudged                                    | nudgeVerifiesWithAnnouncedKey |
// | L1      | over 383 B           | -                             | neither                          | none here: dropped by SyncPacket.decode (SyncPacketTests); in the app the sender is always a friend or announced |
// | L1      | nudge for B replayed to C | learned                  | keyFor                           | C surfaces nothing; a nudge signed for C does surface | replayedNudgeIsDropped |
// | L2      | -                    | learned / requested on demand | -                                | pull returns the record; responder sees the puller's identity | oversizedRecordNudgesThenPulls |
// | L2      | reply over 1 MB      | -                             | -                                | none here: capSyncReply is unit-tested by the kernel lane; the world would take minutes to carry 1 MB |
// | L2      | raw destination (hub)| learned                       | -                                | raw msgpack in and out, identified         | hubRequestIsRawAndIdentified |
// | L3      | -                    | never reachable               | -                                | .timeout at 20 s, no link, nothing awaited | unreachablePullThrows |
// | L3      | -                    | runtime stopped               | -                                | .stopped at once                           | unreachablePullThrows (tail) |
// | L3      | two pulls, one times out as a link comes up | -     | -                                | none here: the timing cannot be forced over carried frames; MeshRootTests.lateAbandonKeepsNewerOpen |
// | L4      | fits                 | learned again after restart   | n/a                              | arrives after both ends stop and start     | stopThenStartDeliversAgain |
//
// Cost guards paired with the "it arrives" rows: one inline delivery to one recipient is ONE frame
// up from the sender; every delivery arrives exactly once; an unreachable pull holds no link, no
// awaited open and no waiter.
//
// NOT MODELLED (a pass here says nothing about these): rnsd/Gaefu itself (the relay is ReTiCA's
// transport node); the push hub and APNs (`injectPushed` is not exercised end to end: building a
// pushed packet needs a hub); background suspension of the process (stop/start is called directly);
// latency, reordering, partial frames; SyncFeature, the record store and authorization; a second relay.

private let issuedAt: UInt64 = 1_790_000_000_000

/// A profile record by `identity`: a short bio fits one packet, a long one does not.
private func profileRecord(by identity: Identity, bio: String) -> RecordEnvelope {
    let author = IdentityHash(unchecked: identity.hash)
    let record = try! Signer(identity).sign(ProfileBody(displayName: "Ada", bio: bio), kind: .profile,
                                            scope: .publicLog(author), issuedAt: issuedAt)
    return RecordEnvelope(record)!
}

private let longBio = String(repeating: "much to say ", count: 60)

@MainActor
private func startedPhones(_ names: [String], knowsEveryone: Bool = true) async -> (MeshWorld, [LivePhone]) {
    let world = MeshWorld()
    await world.startRelay()
    let phones = names.map { world.phone($0, displayName: $0, knowsEveryone: knowsEveryone) }
    for phone in phones { phone.start() }
    return (world, phones)
}

/// Run `body` while the world's time advances (up to `seconds`); its outcome, or nil if it never ended.
@MainActor
private func outcome<T: Sendable>(in world: MeshWorld, upTo seconds: Int,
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

@Suite("MeshClient.live end to end", .serialized)
@MainActor
struct MeshClientLiveTests {

    @Test("a small record arrives inline, once, verifying, on every subscriber; it costs one frame up; I never send to myself")
    func smallRecordArrivesInline() async {
        let (world, phones) = await startedPhones(["A", "B"])
        let (a, b) = (phones[0], phones[1])
        #expect(await world.advance(upTo: 30) { a.hasPath(to: b) })
        let second = EventLog()
        let stream = b.client.incoming()
        let listener = Task { for await event in stream { second.append(event) } }
        await world.settle()

        let record = profileRecord(by: a.identity, bio: "hi")
        let before = world.framesCarried(for: a).up
        await a.client.deliver(record, [b.id, a.id])
        await world.settle()
        #expect(world.framesCarried(for: a).up - before == 1, "one inline delivery is one frame up")

        #expect(await world.advance(upTo: 10) { !b.events.records.isEmpty })
        await world.advance(seconds: 10)
        #expect(b.events.records.count == 1, "exactly once")
        let received = b.events.records.first.flatMap(RecordEnvelope.init(verifying:))
        #expect(received?.id == record.id)
        #expect(b.events.nudges.isEmpty)
        #expect(second.records.count == 1, "a second subscriber sees it too")
        #expect(a.events.records.isEmpty, "nothing to myself")
        listener.cancel()
        await world.shutDown()
    }

    @Test("a record sent before the recipient was ever online is delivered once after it announces")
    func pathlessDeliveryArrivesAfterAnnounce() async {
        let world = MeshWorld()
        await world.startRelay()
        let a = world.phone("A"); let b = world.phone("B")
        a.start()
        #expect(await world.advance(upTo: 10) { a.isOnline })

        await a.client.deliver(profileRecord(by: a.identity, bio: "early"), [b.id])
        await world.advance(seconds: 3)
        #expect(b.events.records.isEmpty)

        b.start()
        #expect(await world.advance(upTo: 30) { !b.events.records.isEmpty })
        await world.advance(seconds: 10)
        #expect(b.events.records.count == 1)
        await world.shutDown()
    }

    @Test("an oversized record arrives as a nudge naming scope, id, kind and sender; the pull returns it and the server sees who pulled")
    func oversizedRecordNudgesThenPulls() async throws {
        let (world, phones) = await startedPhones(["A", "B"])
        let (a, b) = (phones[0], phones[1])
        #expect(await world.advance(upTo: 30) { a.hasPath(to: b) })
        let big = profileRecord(by: a.identity, bio: longBio)
        #expect(big.bytes.count > SyncPacket.maxPlaintext)
        let requesters = LockIsolated<[IdentityHash?]>([])
        await a.client.serve { request, requester in
            requesters.withValue { $0.append(requester) }
            return SyncReply(records: request.scope == big.scope && !request.have.contains(big.id) ? [big.bytes] : [])
        }

        await a.client.deliver(big, [b.id])
        #expect(await world.advance(upTo: 10) { !b.events.nudges.isEmpty })
        await world.advance(seconds: 5)
        #expect(b.events.records.isEmpty)
        #expect(b.events.nudges.count == 1)
        let nudge = try #require(b.events.nudges.first)
        #expect(nudge.scope == big.scope)
        #expect(nudge.record == big.id)
        #expect(nudge.kind == .profile)
        #expect(nudge.from == a.id)

        let client = b.client
        let peer = nudge.from
        let pulled = await outcome(in: world, upTo: 45) {
            try await client.pull(SyncRequest(scope: big.scope, have: [], since: 0), peer)
        }
        let reply = try #require(try pulled?.get())
        #expect(reply.records.compactMap(RecordEnvelope.init(verifying:)).map(\.id) == [big.id])
        #expect(requesters.value == [b.id], "the server saw the puller's identity")
        #expect(await world.advance(upTo: 10) { a.runtime.openLinkCount == 0 && b.runtime.openLinkCount == 0 },
                "the pull's link is closed on both sides")
        await world.shutDown()
    }

    @Test("a nudge whose sender only announced (keyFor knows no one) verifies with the announced key")
    func nudgeVerifiesWithAnnouncedKey() async {
        let world = MeshWorld()
        await world.startRelay()
        let a = world.phone("A", knowsEveryone: false); let b = world.phone("B", knowsEveryone: false)
        b.start()
        #expect(await world.advance(upTo: 10) { b.isOnline })
        a.start()   // A's announce now reaches B through the relay
        #expect(await world.advance(upTo: 30) {
            b.runtime.store.state.endpoint.recall(identityHash: a.identity.hash) != nil
        })

        await a.client.deliver(profileRecord(by: a.identity, bio: longBio), [b.id])
        #expect(await world.advance(upTo: 30) { !b.events.nudges.isEmpty })
        #expect(b.events.nudges.map(\.from) == [a.id])
        await world.shutDown()
    }

    @Test("a nudge signed for B and replayed to C is not surfaced on C; one signed for C is")
    func replayedNudgeIsDropped() async {
        let (world, phones) = await startedPhones(["A", "B", "C"])
        let (a, b, c) = (phones[0], phones[1], phones[2])
        #expect(await world.advance(upTo: 30) { a.hasPath(to: b) && a.hasPath(to: c) })
        let big = profileRecord(by: a.identity, bio: longBio)
        let forB = MeshRuntime.packets(for: big, to: [b.id], sender: a.identity)
        #expect(forB.count == 1)

        // Whoever holds B's copy re-encrypts it to C.
        a.runtime.store.send(.sendPacket(to: c.id, plaintext: forB[0].1))
        await world.advance(seconds: 10)
        #expect(c.events.nudges.isEmpty, "a nudge for B is refused on C")

        // Control: C does accept a nudge from A signed for C (the refusal is the recipient binding).
        await a.client.deliver(big, [c.id])
        #expect(await world.advance(upTo: 10) { !c.events.nudges.isEmpty })
        #expect(c.events.nudges.count == 1)
        await world.shutDown()
    }

    @Test("a pull to a peer that never comes online throws .timeout at 20 s and leaves no link; a stopped runtime refuses at once")
    func unreachablePullThrows() async {
        let world = MeshWorld()
        await world.startRelay()
        let a = world.phone("A"); let b = world.phone("B")
        a.start()
        #expect(await world.advance(upTo: 10) { a.isOnline })

        let started = world.elapsed
        let client = a.client
        let peer = b.id
        let pulled = await outcome(in: world, upTo: 40) {
            try await client.pull(SyncRequest(scope: .publicLog(peer), have: [], since: 0), peer)
        }
        let took = world.elapsed - started
        guard case let .failure(error)? = pulled else {
            Issue.record("the pull did not fail: \(String(describing: pulled))")
            return
        }
        #expect(error as? MeshLinkError == .timeout)
        #expect(took >= .seconds(20) && took <= .seconds(21), "took \(took)")
        #expect(a.runtime.openLinkCount == 0)
        #expect(a.runtime.store.state.awaitedLinks.isEmpty)
        #expect(a.runtime.store.state.parkedLinkOpens.isEmpty)
        #expect(a.runtime.requests.correlator.pendingCount == 0)

        a.stop()
        let refused = await outcome(in: world, upTo: 1) {
            try await client.pull(SyncRequest(scope: .publicLog(peer), have: [], since: 0), peer)
        }
        guard case let .failure(stopped)? = refused else {
            Issue.record("a stopped runtime pulled: \(String(describing: refused))")
            return
        }
        #expect(stopped as? MeshRuntimeError == .stopped)
        await world.shutDown()
    }

    @Test("after both phones stop and start again, delivery works again")
    func stopThenStartDeliversAgain() async {
        let (world, phones) = await startedPhones(["A", "B"])
        let (a, b) = (phones[0], phones[1])
        #expect(await world.advance(upTo: 30) { a.hasPath(to: b) })
        await a.client.deliver(profileRecord(by: a.identity, bio: "one"), [b.id])
        #expect(await world.advance(upTo: 10) { b.events.records.count == 1 })

        a.stop(); b.stop()
        await world.advance(seconds: 5)
        #expect(!a.isOnline && !b.isOnline)
        a.start(); b.start()
        #expect(await world.advance(upTo: 30) { a.isOnline && b.isOnline && world.relayHasPath(to: b.id) })

        await a.client.deliver(profileRecord(by: a.identity, bio: "two"), [b.id])
        #expect(await world.advance(upTo: 30) { b.events.records.count == 2 })
        await world.advance(seconds: 10)
        #expect(b.events.records.count == 2, "each delivered once")
        #expect(b.events.value.filter { $0 == .transportOnline }.count == 2, "online reported on each start")
        await world.shutDown()
    }

    @Test("a hub request to a raw destination sends and returns msgpack as is, over an identified link")
    func hubRequestIsRawAndIdentified() async throws {
        let (world, phones) = await startedPhones(["A", "B"])
        let (a, b) = (phones[0], phones[1])
        #expect(await world.advance(upTo: 30) { a.hasPath(to: b) })
        let requesters = LockIsolated<[IdentityHash?]>([])
        await b.client.serve { _, requester in
            requesters.withValue { $0.append(requester) }
            return SyncReply(records: [Data("{}".utf8)])
        }
        // B's sync destination stands in for a hub: it answers a msgpack `.bin` (which a raw request
        // must pass through untouched) with a msgpack `.bin` (which must come back untouched).
        let body = try JSONEncoder().encode(SyncRequest(scope: .publicLog(b.id), have: [], since: 0))
        let client = a.client
        let destination = MeshRoot.syncDestination(for: b.id)
        let answered = await outcome(in: world, upTo: 45) {
            try await client.hubRequest(destination, SocialConfig.syncRequestPath, MsgPack.encode(.bin(body)))
        }
        let raw = try #require(try answered?.get())
        guard case let .bin(json)? = MsgPack.decodeValue(raw) else {
            Issue.record("the reply was not returned as raw msgpack")
            return
        }
        #expect(try JSONDecoder().decode(SyncReply.self, from: json) == SyncReply(records: [Data("{}".utf8)]))
        #expect(requesters.value == [a.id])
        await world.shutDown()
    }
}

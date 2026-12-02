import Foundation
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

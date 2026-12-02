import Foundation
import Testing
import ComposableArchitecture
import ReTiCA
import ReTiCANode
import ReTiCAInterfaces
import ReTiCATransport
import SocialKernel
import SocialNotify
@testable import SocialMesh

// Unit tests of `MeshRoot` against ReTiCA's real `TransportEndpoint` with a socket that never
// connects: the endpoint's state is set by hand (an interface up, a learned path) and the actions
// `MeshRoot` sends are recorded. The end-to-end behaviour over carried frames is `MeshWorldTests`.

private let tcp = InterfaceID("tcp")

private func idHash(_ identity: Identity) -> IdentityHash { IdentityHash(unchecked: identity.hash) }

private func syncDest(_ identity: Identity) -> Data { SocialSyncDestination.hash(forIdentityHash: identity.hash) }

@MainActor
private func makeState(
    me: Identity,
    learned: [Data: Identity] = [:],
    syncHash: Data? = nil,
    pending: [Data: [Data]] = [:],
    interfaceUp: Bool = true
) -> MeshRoot.State {
    var endpoint = TransportEndpoint.State.tcp(TCPEndpoint.State(host: "h", port: 4242, reconnectOnDrop: false))
    // A learned entry names the "tcp" interface; it is usable only while that interface is connected.
    if interfaceUp { endpoint.transport.interfaces[tcp] = .tcp }
    for (hash, identity) in learned {
        endpoint.transport.learned[hash] = LearnedDestination(
            identity: identity, appData: nil, ratchet: nil,
            interfaceID: tcp, hops: 1, nextHop: nil, announceEmitted: 0)
    }
    return MeshRoot.State(identity: me, endpoint: endpoint, syncHash: syncHash, pendingByDestination: pending)
}

/// Every action a store processed. `MeshRoot.Action` is not `Sendable` (ReTiCA's endpoint action
/// is not), so the log is locked by hand.
final class ActionLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: [MeshRoot.Action] = []
    func append(_ action: MeshRoot.Action) { lock.lock(); _value.append(action); lock.unlock() }
    func clear() { lock.lock(); _value = []; lock.unlock() }
    var value: [MeshRoot.Action] { lock.lock(); defer { lock.unlock() }; return _value }
}

/// Records every action the store processes (received effect actions included), so a test can
/// count what `MeshRoot` sent with exhaustivity off.
@MainActor
private func makeStore(
    _ state: MeshRoot.State,
    clock: TestClock<Duration> = TestClock(),
    actions: ActionLog
) -> TestStore<MeshRoot.State, MeshRoot.Action> {
    let store = TestStore(initialState: state) {
        CombineReducers {
            Reduce<MeshRoot.State, MeshRoot.Action> { _, action in
                actions.append(action)
                return .none
            }
            MeshRoot()
        }
    } withDependencies: {
        $0.continuousClock = clock
        $0.date = .constant(Date(timeIntervalSince1970: 1_790_000_000))
        $0.transportDate = .constant(Date(timeIntervalSince1970: 1_790_000_000))
        $0.uuid = .incrementing
        $0.randomBytes = .liveValue
        $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } }, send: { _ in }, close: {})
    }
    store.exhaustivity = .off
    return store
}

// MARK: - Readers over the recorded actions

private func announces(_ actions: [MeshRoot.Action]) -> [(hash: Data, appData: Data?)] {
    actions.compactMap {
        if case let .endpoint(.announce(hash, appData)) = $0 { return (hash, appData) }
        return nil
    }
}

private func registrations(_ actions: [MeshRoot.Action]) -> [Destination] {
    actions.compactMap {
        if case let .endpoint(.registerLocalDestination(destination, _)) = $0 { return destination }
        return nil
    }
}

private func sends(_ actions: [MeshRoot.Action]) -> [(destination: Data, plaintext: Data)] {
    actions.compactMap {
        if case let .endpoint(.send(destination, plaintext, _)) = $0 { return (destination, plaintext) }
        return nil
    }
}

private func pathRequests(_ actions: [MeshRoot.Action]) -> [Data] {
    actions.compactMap {
        if case let .endpoint(.requestPath(destination)) = $0 { return destination }
        return nil
    }
}

private func linkOpens(_ actions: [MeshRoot.Action]) -> [Data] {
    actions.compactMap {
        if case let .endpoint(.openLink(destination)) = $0 { return destination }
        return nil
    }
}

private func linkCloses(_ actions: [MeshRoot.Action]) -> [Data] {
    actions.compactMap {
        if case let .endpoint(.closeLink(linkID)) = $0 { return linkID }
        return nil
    }
}

private func delegates(_ actions: [MeshRoot.Action]) -> [MeshRoot.Action.Delegate] {
    actions.compactMap {
        if case let .delegate(delegate) = $0 { return delegate }
        return nil
    }
}

@Suite("MeshRoot")
@MainActor
struct MeshRootTests {

    // MARK: Registration and announce

    @Test("the first connect registers reticasocial.sync once and announces it with the display name; a second connect does not register again")
    func firstConnectRegistersOnceAndAnnounces() async {
        let me = Identity()
        let actions = ActionLog()
        var state = makeState(me: me, interfaceUp: false)
        state.announceAppData = Data("Ada".utf8)
        let store = makeStore(state, actions: actions)

        await store.send(.endpoint(.transport(.interfaceConnected(tcp, .tcp))))
        await store.skipReceivedActions(strict: false)

        let registered = registrations(actions.value)
        #expect(registered.count == 1)
        #expect(registered.first?.appName == "reticasocial")
        #expect(registered.first?.aspects == ["sync"])
        #expect(registered.first?.hash == syncDest(me))
        #expect(store.state.syncHash == syncDest(me))
        #expect(announces(actions.value).map(\.hash) == [syncDest(me)])
        #expect(announces(actions.value).first?.appData == Data("Ada".utf8))
        #expect(delegates(actions.value) == [.online])

        await store.send(.endpoint(.transport(.interfaceConnected(InterfaceID("ble-peer"), .tcp))))
        await store.skipReceivedActions(strict: false)
        #expect(registrations(actions.value).count == 1, "registered once, whatever connects next")
        #expect(!store.state.endpoint.transport.localDestinations.keys.contains(
            Data(Destination.hash(identityHash: me.hash, appName: "lxmf", aspects: ["delivery"]))),
            "never lxmf.delivery")
    }

    @Test(".start registers before the drivers start; the connect that follows announces without registering again")
    func startRegistersThenConnectAnnounces() async {
        let me = Identity()
        let actions = ActionLog()
        let store = makeStore(makeState(me: me, interfaceUp: false), actions: actions)

        await store.send(.start)
        await store.skipReceivedActions(strict: false)
        #expect(registrations(actions.value).count == 1)
        #expect(announces(actions.value).isEmpty, "nothing is announced while offline")

        await store.send(.endpoint(.transport(.interfaceConnected(tcp, .tcp))))
        await store.skipReceivedActions(strict: false)
        #expect(registrations(actions.value).count == 1)
        #expect(announces(actions.value).map(\.hash) == [syncDest(me)])
    }

    @Test("announces inside the 5 s window: one now, then exactly one trailing announce carrying the newest name")
    func announcesInsideWindowCoalesce() async {
        let me = Identity()
        let clock = TestClock()
        let actions = ActionLog()
        let store = makeStore(makeState(me: me, syncHash: syncDest(me)), clock: clock, actions: actions)

        await store.send(.announce("Ada"))
        await store.skipReceivedActions(strict: false)
        #expect(announces(actions.value).count == 1, "the first announce goes out at once")

        await clock.advance(by: .seconds(1))
        await store.send(.announce("Ada L"))
        await clock.advance(by: .seconds(1))
        await store.send(.announce("Ada Lovelace"))
        await store.skipReceivedActions(strict: false)
        #expect(announces(actions.value).count == 1, "inside the window: none yet")
        #expect(store.state.trailingAnnounceScheduled)

        await clock.advance(by: .seconds(2))
        await store.skipReceivedActions(strict: false)
        #expect(announces(actions.value).count == 1, "not before the window ends")
        await clock.advance(by: .seconds(1))
        await store.skipReceivedActions(strict: false)
        let sent = announces(actions.value)
        #expect(sent.count == 2, "one trailing announce for both in-window requests")
        #expect(sent.last?.appData == Data("Ada Lovelace".utf8))

        await clock.run()
        await store.skipReceivedActions(strict: false)
        #expect(announces(actions.value).count == 2, "nothing further is scheduled")
    }

    @Test("offline → online inside the window announces at once, without a trailing duplicate; offline is reported")
    func backOnlineAnnouncesAtOnce() async {
        let me = Identity()
        let clock = TestClock()
        let actions = ActionLog()
        let store = makeStore(makeState(me: me, syncHash: syncDest(me), interfaceUp: false), clock: clock, actions: actions)

        await store.send(.endpoint(.transport(.interfaceConnected(tcp, .tcp))))
        await store.skipReceivedActions(strict: false)
        await clock.advance(by: .seconds(1))
        await store.send(.endpoint(.transport(.interfaceDisconnected(tcp))))
        await store.send(.endpoint(.transport(.interfaceConnected(tcp, .tcp))))
        await store.skipReceivedActions(strict: false)
        #expect(announces(actions.value).count == 2)
        #expect(delegates(actions.value) == [.online, .offline, .online])

        await clock.advance(by: .seconds(5))
        await store.skipReceivedActions(strict: false)
        #expect(announces(actions.value).count == 2)
    }

    @Test("an announce while offline is kept for the next connect, not sent")
    func announceWhileOfflineIsDeferred() async {
        let me = Identity()
        let actions = ActionLog()
        let store = makeStore(makeState(me: me, syncHash: syncDest(me), interfaceUp: false), actions: actions)

        await store.send(.announce("Grace"))
        await store.skipReceivedActions(strict: false)
        #expect(announces(actions.value).isEmpty)

        await store.send(.endpoint(.transport(.interfaceConnected(tcp, .tcp))))
        await store.skipReceivedActions(strict: false)
        #expect(announces(actions.value).map(\.appData) == [Data("Grace".utf8)])
    }

    // MARK: Packets

    @Test("a packet to a peer with a usable path goes out at once")
    func packetToPathedPeerSendsImmediately() async {
        let me = Identity(); let peer = Identity()
        let actions = ActionLog()
        let store = makeStore(makeState(me: me, learned: [syncDest(peer): peer]), actions: actions)

        await store.send(.sendPacket(to: idHash(peer), plaintext: Data([1, 2, 3])))
        await store.skipReceivedActions(strict: false)
        #expect(sends(actions.value).map(\.destination) == [syncDest(peer)])
        #expect(sends(actions.value).map(\.plaintext) == [Data([1, 2, 3])])
        #expect(store.state.pendingByDestination.isEmpty)
    }

    @Test("a packet to a pathless peer is queued and its path requested; learning the path sends the queue in order")
    func pathlessPacketQueuesThenFlushesInOrder() async {
        let me = Identity(); let peer = Identity()
        let dest = syncDest(peer)
        let actions = ActionLog()
        let store = makeStore(makeState(me: me), actions: actions)

        await store.send(.sendPacket(to: idHash(peer), plaintext: Data([1])))
        await store.send(.sendPacket(to: idHash(peer), plaintext: Data([2])))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.pendingByDestination[dest] == [Data([1]), Data([2])])
        #expect(pathRequests(actions.value) == [dest, dest])
        #expect(sends(actions.value).isEmpty)

        // The path arrives (as the router records it), then the router reports it.
        var withPath = store.state
        withPath.endpoint.transport.learned[dest] = LearnedDestination(
            identity: peer, appData: nil, interfaceID: tcp, hops: 1, nextHop: nil, announceEmitted: 0)
        let flushed = makeStore(withPath, actions: actions)
        actions.clear()
        await flushed.send(.endpoint(.delegate(.pathLearned(destinationHash: dest, hops: 1))))
        await flushed.skipReceivedActions(strict: false)
        #expect(sends(actions.value).map(\.plaintext) == [Data([1]), Data([2])])
        #expect(flushed.state.pendingByDestination[dest] == nil)
    }

    @Test("the queue per destination holds 4: a fifth packet drops the oldest")
    func fifthQueuedPacketDropsOldest() async {
        let me = Identity(); let peer = Identity()
        let store = makeStore(makeState(me: me), actions: ActionLog())

        for i in 0..<5 { await store.send(.sendPacket(to: idHash(peer), plaintext: Data([UInt8(i)]))) }
        #expect(MeshRoot.maxPendingPerDestination == 4)
        #expect(store.state.pendingByDestination[syncDest(peer)] == (1..<5).map { Data([UInt8($0)]) })
    }

    @Test("a packet to a learned peer whose interface is down is queued, not sent into a dead interface")
    func packetOnDownInterfaceQueues() async {
        let me = Identity(); let peer = Identity()
        let actions = ActionLog()
        let store = makeStore(makeState(me: me, learned: [syncDest(peer): peer], interfaceUp: false), actions: actions)

        await store.send(.sendPacket(to: idHash(peer), plaintext: Data([9])))
        await store.skipReceivedActions(strict: false)
        #expect(sends(actions.value).isEmpty)
        #expect(store.state.pendingByDestination[syncDest(peer)] == [Data([9])])
    }

    @Test("sendFailed(interfaceUnavailable) queues the packet just sent again and asks for the path")
    func sendFailedRequeues() async {
        let me = Identity(); let peer = Identity()
        let dest = syncDest(peer)
        let actions = ActionLog()
        let store = makeStore(makeState(me: me, learned: [dest: peer]), actions: actions)

        await store.send(.sendPacket(to: idHash(peer), plaintext: Data([7])))
        await store.skipReceivedActions(strict: false)
        await store.send(.endpoint(.delegate(.sendFailed(destinationHash: dest, reason: .interfaceUnavailable))))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.pendingByDestination[dest] == [Data([7])])
        #expect(pathRequests(actions.value) == [dest])
    }

    @Test("a packet to our sync destination is surfaced; one to any other local destination is not")
    func onlyOurPacketsAreSurfaced() async {
        let me = Identity()
        let actions = ActionLog()
        let store = makeStore(makeState(me: me, syncHash: syncDest(me)), actions: actions)

        await store.send(.endpoint(.delegate(.messageReceived(
            destinationHash: Data(repeating: 0xAB, count: 16), plaintext: Data([0xEE]),
            packetHash: Data(repeating: 1, count: 32), interfaceID: tcp))))
        await store.send(.endpoint(.delegate(.messageReceived(
            destinationHash: syncDest(me), plaintext: Data([0x42]),
            packetHash: Data(repeating: 2, count: 32), interfaceID: tcp))))
        await store.skipReceivedActions(strict: false)
        #expect(delegates(actions.value) == [.packet(Data([0x42]))])
    }

    // MARK: Announce filter

    @Test("a peer's reticasocial.sync announce is a peer (its identity hash); its lxmf.delivery and unknown hashes are not")
    func announceFilter() async {
        let me = Identity(); let peer = Identity()
        let lxmf = Data(Destination.hash(identityHash: peer.hash, appName: "lxmf", aspects: ["delivery"]))
        let actions = ActionLog()
        let store = makeStore(makeState(me: me, learned: [syncDest(peer): peer, lxmf: peer]), actions: actions)

        await store.send(.endpoint(.delegate(.announceReceived(destinationHash: lxmf, hops: 1, isPathResponse: false, appData: nil))))
        await store.send(.endpoint(.delegate(.announceReceived(
            destinationHash: Data(repeating: 0x11, count: 16), hops: 1, isPathResponse: false, appData: nil))))
        await store.skipReceivedActions(strict: false)
        #expect(delegates(actions.value).isEmpty)

        await store.send(.endpoint(.delegate(.announceReceived(
            destinationHash: syncDest(peer), hops: 1, isPathResponse: false, appData: Data("Bo".utf8)))))
        await store.skipReceivedActions(strict: false)
        #expect(delegates(actions.value) == [.peerReachable(idHash(peer))])
    }

    // MARK: Links

    @Test("openLink to a pathed peer opens at once; to a pathless one it waits for the path, then opens")
    func openLinkParksUntilPath() async {
        let me = Identity(); let pathed = Identity(); let pathless = Identity()
        let actions = ActionLog()
        let store = makeStore(makeState(me: me, learned: [syncDest(pathed): pathed]), actions: actions)

        await store.send(.openLink(destination: syncDest(pathed), ticket: UUID()))
        await store.send(.openLink(destination: syncDest(pathless), ticket: UUID()))
        await store.skipReceivedActions(strict: false)
        #expect(linkOpens(actions.value).contains(syncDest(pathed)))
        #expect(!linkOpens(actions.value).contains(syncDest(pathless)))
        #expect(pathRequests(actions.value) == [syncDest(pathless)])
        #expect(store.state.parkedLinkOpens[syncDest(pathless)]?.count == 1)

        var learnedState = store.state
        learnedState.endpoint.transport.learned[syncDest(pathless)] = LearnedDestination(
            identity: pathless, appData: nil, interfaceID: tcp, hops: 1, nextHop: nil, announceEmitted: 0)
        actions.clear()
        let later = makeStore(learnedState, actions: actions)
        await later.send(.endpoint(.delegate(.pathLearned(destinationHash: syncDest(pathless), hops: 1))))
        await later.skipReceivedActions(strict: false)
        #expect(linkOpens(actions.value).contains(syncDest(pathless)))
        #expect(later.state.parkedLinkOpens.isEmpty)
    }

    @Test("an abandoned parked open is never opened when the path arrives")
    func abandonedParkedOpenStaysClosed() async {
        let me = Identity(); let peer = Identity()
        let actions = ActionLog()
        let store = makeStore(makeState(me: me), actions: actions)

        let ticket = UUID()
        await store.send(.openLink(destination: syncDest(peer), ticket: ticket))
        await store.send(.abandonLink(destination: syncDest(peer), ticket: ticket))
        #expect(store.state.parkedLinkOpens.isEmpty)
        #expect(store.state.awaitedLinks.isEmpty)

        var learnedState = store.state
        learnedState.endpoint.transport.learned[syncDest(peer)] = LearnedDestination(
            identity: peer, appData: nil, interfaceID: tcp, hops: 1, nextHop: nil, announceEmitted: 0)
        actions.clear()
        let later = makeStore(learnedState, actions: actions)
        await later.send(.endpoint(.delegate(.pathLearned(destinationHash: syncDest(peer), hops: 1))))
        await later.skipReceivedActions(strict: false)
        #expect(linkOpens(actions.value).isEmpty)
    }

    @Test("an outbound link with an opener waiting is reported; one nobody waits for is closed")
    func orphanLinkIsClosed() async {
        let me = Identity(); let peer = Identity()
        let dest = syncDest(peer)
        let actions = ActionLog()
        var state = makeState(me: me, learned: [dest: peer], syncHash: syncDest(me))
        state.awaitedLinks[dest] = [UUID()]
        let store = makeStore(state, actions: actions)
        let first = Data(repeating: 0x0A, count: 16)
        let second = Data(repeating: 0x0B, count: 16)

        await store.send(.endpoint(.delegate(.linkEstablished(linkID: first, destinationHash: dest))))
        await store.send(.endpoint(.delegate(.linkEstablished(linkID: second, destinationHash: dest))))
        await store.skipReceivedActions(strict: false)
        #expect(delegates(actions.value) == [.linkEstablished(linkID: first, destination: dest)])
        #expect(linkCloses(actions.value) == [second])
    }

    // The race the first mesh lane reported. Pull 1 times out in the same main-actor turn its link
    // comes up: the correlator has already dropped pull 1's waiter, so the link finds no taker and
    // is closed, while pull 1's `abandonLink` is still queued behind it. Pull 2 opens meanwhile.
    // With a COUNT, the late abandon then decremented pull 2's slot too, and pull 2's own link was
    // closed as an orphan (pull 2 timed out). With tickets the late abandon is a no-op.
    @Test("an abandon that arrives after its open's link came up does not take a newer open's place")
    func lateAbandonKeepsNewerOpen() async {
        let me = Identity(); let peer = Identity()
        let dest = syncDest(peer)
        let actions = ActionLog()
        let store = makeStore(makeState(me: me, learned: [dest: peer], syncHash: syncDest(me)), actions: actions)
        let first = UUID(), second = UUID()
        let linkOne = Data(repeating: 0x01, count: 16)
        let linkTwo = Data(repeating: 0x02, count: 16)

        await store.send(.openLink(destination: dest, ticket: first))
        await store.send(.endpoint(.delegate(.linkEstablished(linkID: linkOne, destinationHash: dest))))
        await store.send(.openLink(destination: dest, ticket: second))
        await store.send(.abandonLink(destination: dest, ticket: first))
        await store.send(.endpoint(.delegate(.linkEstablished(linkID: linkTwo, destinationHash: dest))))
        await store.skipReceivedActions(strict: false)

        #expect(delegates(actions.value).contains(.linkEstablished(linkID: linkTwo, destination: dest)),
                "pull 2's link is handed out, not closed")
        #expect(!linkCloses(actions.value).contains(linkTwo))
        #expect(store.state.awaitedLinks.isEmpty)
    }

    @Test("a raw request is sent as is and its response surfaced as is")
    func rawRequestIsNotWrapped() async {
        let me = Identity()
        let actions = ActionLog()
        let store = makeStore(makeState(me: me), actions: actions)
        let linkID = Data(repeating: 0x0D, count: 16)
        let map = MsgPack.encode(.map([.init("op", .string("register"))]))

        await store.send(.sendRawRequest(linkID: linkID, path: "push/register", data: map))
        await store.send(.endpoint(.delegate(.responseReceived(linkID: linkID, requestID: Data([1]), data: map))))
        await store.skipReceivedActions(strict: false)

        let sent = actions.value.compactMap { action -> Data? in
            if case let .endpoint(.sendRequestOverLink(_, "push/register", data, _)) = action { return data }
            return nil
        }
        #expect(sent == [map])
        #expect(delegates(actions.value) == [.responseReceived(linkID: linkID, body: map)])
    }

    @Test("an inbound link to our own sync destination is never closed as an orphan")
    func inboundLinkIsNeverClosed() async {
        let me = Identity()
        let actions = ActionLog()
        let store = makeStore(makeState(me: me, syncHash: syncDest(me)), actions: actions)

        await store.send(.endpoint(.delegate(.linkEstablished(linkID: Data(repeating: 1, count: 16), destinationHash: syncDest(me)))))
        await store.skipReceivedActions(strict: false)
        #expect(linkCloses(actions.value).isEmpty)
        #expect(delegates(actions.value).isEmpty)
    }

    @Test("request and response bodies travel as msgpack .bin; a non-bin response fails the request")
    func msgpackWrapping() async {
        let me = Identity()
        let actions = ActionLog()
        let store = makeStore(makeState(me: me), actions: actions)
        let linkID = Data(repeating: 0x0C, count: 16)
        let body = Data("{\"have\":[]}".utf8)

        await store.send(.sendRequest(linkID: linkID, path: SocialConfig.syncRequestPath, body: body))
        await store.send(.endpoint(.delegate(.responseReceived(linkID: linkID, requestID: Data([1]), data: MsgPack.encode(.bin(body))))))
        await store.send(.endpoint(.delegate(.responseReceived(linkID: linkID, requestID: Data([2]), data: MsgPack.encode(.string("x"))))))
        await store.skipReceivedActions(strict: false)

        let requests = actions.value.compactMap { action -> Data? in
            if case let .endpoint(.sendRequestOverLink(_, path, data, _)) = action, path == SocialConfig.syncRequestPath { return data }
            return nil
        }
        #expect(requests == [MsgPack.encode(.bin(body))])
        #expect(delegates(actions.value) == [.responseReceived(linkID: linkID, body: body), .requestFailed(linkID: linkID)])
    }

    @Test("a request on a link that is not to our sync destination is not surfaced")
    func requestOnUnknownLinkIsDropped() async {
        let me = Identity()
        let actions = ActionLog()
        let store = makeStore(makeState(me: me, syncHash: syncDest(me)), actions: actions)

        await store.send(.endpoint(.delegate(.requestReceived(
            linkID: Data(repeating: 3, count: 16), requestID: Data([1]),
            pathHash: MeshRoot.pathHash(SocialConfig.syncRequestPath), data: MsgPack.encode(.bin(Data([1])))))))
        await store.skipReceivedActions(strict: false)
        #expect(delegates(actions.value).isEmpty)
    }

    // MARK: Relays

    @Test("State(identity:relays:) dials each enabled relay once, in order")
    func relaysBecomeTCPClients() {
        let a = MeshRelay(host: "a.test", port: 1)
        let b = MeshRelay(host: "b.test", port: 2)
        let off = MeshRelay(host: "c.test", port: 3, enabled: false)
        let state = MeshRoot.State(identity: Identity(), relays: [a, off, b, MeshRelay(host: "a.test", port: 1, enabled: true)],
                                   displayName: "Ada")
        #expect(state.endpoint.tcpClients.ids == [a.interfaceID, b.interfaceID])
        #expect(state.announceAppData == Data("Ada".utf8))
    }
}

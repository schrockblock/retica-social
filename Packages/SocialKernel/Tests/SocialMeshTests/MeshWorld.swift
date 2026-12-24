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

// MARK: - A small simulated mesh: phones running MeshRoot, joined through one relay
//
// Adapted from Nbhd's `NbhdTests/Scenarios/NeighbourhoodWorld.swift` (SimSocket, the carry loop,
// the relay built as TCP-client slots) and ReTiCA's `MessagingWorld`.
//
// Each phone is a real `MeshRoot` store over ReTiCA's real `TransportEndpoint` (router, link plane,
// TCP client interface, HDLC framing), dialling the relay as its one configured `MeshRelay`. The
// relay is a bare ReTiCA `TransportEndpoint` with relaying enabled (`.enableRelay`), as Gaefu is a
// transport node and not a ReticaSocial node: a `MeshRoot` relay would register and announce its
// own `reticasocial.sync` and turn up as a peer.
//
// The edges that are replaced:
//  - the sockets (`TCPConnectionPool`): the world carries every frame a node writes;
//  - time: one `TestClock` drives every timer of every node; the wall clock (`date`,
//    `transportDate`) follows it from a fixed base;
//  - every other dependency resolves to its LIVE value (`context = .live`): the test defaults (a
//    fixed random ramp, unimplemented stubs) would make results depend on the harness, not the
//    code (ReTiCA testing-philosophy §7: repeated path-request tags were dropped).
//  - a Link request's timeout elapses on the same clock (`MeshLinkRequests(sleep:)`).
//
// WHAT THIS HARNESS DOES NOT MODEL. A pass here says nothing about any of these:
//  - The relay is ReTiCA's transport node, not rnsd (Gaefu). How reference RNS relays, rate-limits
//    announces or answers path requests is read, not reproduced.
//  - The push hub (dormant interfaces, APNs) and the notification extension.
//  - Network stamps: the phones run with `NetworkStampPolicy.off` (see `applyClocks`), and the
//    relay enforces none (an RNS 1.6.2 node drops an unstamped announce, path or link request).
//  - Each connection a phone makes is a fresh relay slot, up to `maxConnectionsPerRelayLife`; the
//    relay learns of a drop at once.
//  - Frames arrive whole, in order, with no delay, or not at all: no reordering, latency, partial
//    writes or bandwidth limit.
//  - Time moves only when a test moves it, in steps; what a step sends is carried when it ends.
//  - `MeshNode`s are the MeshRoot layer only; `LivePhone`s run the shipping `MeshRuntime` and
//    `MeshClient.live` (only the sockets and clocks swapped, through `MeshEdges`). Neither runs
//    SyncFeature, the record store or the app.
//  - Bluetooth, LAN, radios; more than one relay.

/// One end of a simulated TCP connection: what its owner wrote, and where the world hands it what arrives.
final class SimSocket: Sendable {
    private struct State {
        var input: AsyncStream<TCPEvent>.Continuation?
        var out: [Data] = []
        var dials = 0
    }
    private let state = LockIsolated(State())

    /// The owner dials: a fresh stream, replacing any earlier one.
    func open() -> AsyncStream<TCPEvent> {
        let (stream, input) = AsyncStream<TCPEvent>.makeStream()
        state.withValue {
            $0.input?.finish()
            $0.input = input
            $0.out = []
            $0.dials += 1
        }
        return stream
    }

    func send(_ frame: Data) { state.withValue { $0.out.append(frame) } }

    /// The owner closes its end.
    func close() {
        state.withValue {
            $0.input?.finish()
            $0.input = nil
        }
    }

    /// Whether the owner has a dial open (connected or still waiting).
    var isOpen: Bool { state.value.input != nil }
    var dials: Int { state.value.dials }

    func deliver(_ event: TCPEvent) { _ = state.value.input?.yield(event) }

    /// The far end went away: the owner is told, and its stream ends.
    func drop(reason: String) {
        state.withValue {
            $0.input?.yield(.disconnected(reason: reason))
            $0.input?.finish()
            $0.input = nil
        }
    }

    func takeOut() -> [Data] {
        state.withValue {
            defer { $0.out = [] }
            return $0.out
        }
    }

    var connection: TCPConnection {
        TCPConnection(open: { _, _ in self.open() }, send: { self.send($0) }, close: { self.close() })
    }

    static let dead = TCPConnection(open: { _, _ in AsyncStream { $0.finish() } }, send: { _ in }, close: {})
}

/// A phone's line to the relay.
@MainActor
private final class Line {
    let phone = SimSocket()
    /// The relay's end of the current connection; nil while not connected.
    var slot: SimSocket?
    /// The phone's dial count the current connection belongs to.
    var connectedDial: Int?
    /// Frames this phone wrote that reached the relay, and frames the relay wrote that reached it.
    var carriedUp = 0
    var carriedDown = 0
}

/// Delegates a node's store emitted. `MeshRoot.Action.Delegate` is Sendable.
final class DelegateLog: Sendable {
    private let log = LockIsolated<[MeshRoot.Action.Delegate]>([])
    func append(_ delegate: MeshRoot.Action.Delegate) { log.withValue { $0.append(delegate) } }
    var value: [MeshRoot.Action.Delegate] { log.value }
    var packets: [Data] {
        value.compactMap { if case let .packet(bytes) = $0 { return bytes } else { return nil } }
    }
    var reachable: [IdentityHash] {
        value.compactMap { if case let .peerReachable(peer) = $0 { return peer } else { return nil } }
    }
    var requests: [(path: String, body: Data, requester: IdentityHash?)] {
        value.compactMap {
            if case let .requestReceived(_, _, path, body, requester) = $0 { return (path, body, requester) }
            return nil
        }
    }
    var blobRequests: [(linkID: Data, requestID: Data, blob: Data, record: RecordID, requester: IdentityHash?)] {
        value.compactMap {
            if case let .blobRequested(linkID, requestID, blob, record, requester) = $0 {
                return (linkID, requestID, blob, record, requester)
            }
            return nil
        }
    }
}

@MainActor
final class MeshWorld {
    nonisolated static let base = Date(timeIntervalSince1970: 1_790_000_000)
    nonisolated static let relay = MeshRelay(host: "relay.sim", port: 4242)
    /// Connections the relay accepts in all (each is one pre-made interface slot).
    static let maxConnectionsPerRelayLife = 16

    let clock = TestClock<Duration>()
    private nonisolated let epoch: TestClock<Duration>.Instant

    private var lines: [String: Line] = [:]
    private(set) var nodes: [MeshNode] = []
    private(set) var phones: [LivePhone] = []
    /// Every phone's public key, by identity hash: what a phone that "knows everyone" (its friends,
    /// in the app) answers `keyFor` from.
    nonisolated let directory = LockIsolated<[IdentityHash: Data]>([:])

    private(set) var relayStore: StoreOf<TransportEndpoint>?
    private var relaySlots: [SimSocket] = []
    private var nextSlot = 0
    private let relayIdentity = Identity()

    init() {
        epoch = clock.now
    }

    // MARK: Time

    nonisolated var elapsed: Duration { epoch.duration(to: clock.now) }

    nonisolated var now: Date {
        let d = elapsed.components
        return Self.base.addingTimeInterval(Double(d.seconds) + Double(d.attoseconds) / 1e18)
    }

    nonisolated func applyClocks(_ values: inout DependencyValues) {
        values.context = .live
        // Except network stamps (`NetworkStampPolicy`): live, every phone would mine its announce
        // stamp at value 25 (tens of seconds of CPU in a debug build) and hold its announces for it,
        // while `settle()` reads real-time quiet as "nothing moves", and the live stamp store would
        // write into this process's UserDefaults. The world's relay does not enforce stamps, so off
        // changes nothing it can observe; stamping is `NetworkStampTests`'.
        values.networkStampPolicy = .off
        values.destinationStampStore = .inert
        let world = self
        let date = DateGenerator { world.now }
        values.continuousClock = clock
        values.date = date
        values.transportDate = date
    }

    // MARK: Building

    /// A phone dialling the relay, not yet started.
    func node(_ name: String, displayName: String? = nil) -> MeshNode {
        precondition(lines[name] == nil, "two nodes named \(name)")
        let line = Line()
        lines[name] = line
        let node = MeshNode(name: name, displayName: displayName, socket: line.phone, world: self)
        nodes.append(node)
        return node
    }

    /// A phone running `MeshRuntime` / `MeshClient.live` dialling the relay, not yet started.
    /// `knowsEveryone`: its `keyFor` answers from `directory`; otherwise it answers nil and nudges
    /// verify only with keys learned from announces.
    func phone(_ name: String, displayName: String? = nil, knowsEveryone: Bool = true,
               maxBlobSends: Int = MediaLimits.standard.maxServing) -> LivePhone {
        precondition(lines[name] == nil, "two phones named \(name)")
        let line = Line()
        lines[name] = line
        let identity = Identity()
        directory.withValue { $0[IdentityHash(unchecked: identity.hash)] = identity.publicKey }
        let socket = line.phone
        let key = MeshWorld.relay.id
        let clock = self.clock
        let world = self
        let edges = MeshEdges(
            dependencies: { values in
                world.applyClocks(&values)
                values.tcpConnectionPool = TCPConnectionPool(connection: { asked in
                    asked == key ? socket.connection : SimSocket.dead
                })
            },
            sleep: { duration in try? await clock.sleep(for: duration) }
        )
        let directory = self.directory
        let keyFor: @Sendable (IdentityHash) -> Data? = { peer in
            knowsEveryone ? directory.value[peer] : nil
        }
        let runtime = MeshRuntime(
            identity: identity, relays: [MeshWorld.relay], displayName: displayName,
            keyFor: keyFor, maxBlobSends: maxBlobSends, edges: edges)
        let phone = LivePhone(name: name, runtime: runtime)
        phones.append(phone)
        return phone
    }

    /// Start the relay (a new, empty transport node with relaying on).
    func startRelay() async {
        precondition(relayStore == nil, "the relay is already running")
        let slots = (0..<Self.maxConnectionsPerRelayLife).map { _ in SimSocket() }
        let byKey = Dictionary(uniqueKeysWithValues: slots.enumerated().map {
            ("c\($0.offset):\(Self.relay.port)", $0.element)
        })
        let clients = IdentifiedArrayOf<TCPEndpoint.State>(uniqueElements: slots.indices.map {
            TCPEndpoint.State(host: "c\($0)", port: Self.relay.port, reconnectOnDrop: false,
                              interfaceID: InterfaceID("tcp:c\($0)"))
        })
        let world = self
        let store = Store(initialState: TransportEndpoint.State(tcpClients: clients)) {
            TransportEndpoint()
        } withDependencies: { values in
            world.applyClocks(&values)
            values.tcpConnectionPool = TCPConnectionPool(connection: { key in byKey[key]?.connection ?? SimSocket.dead })
        }
        relaySlots = slots
        nextSlot = 0
        relayStore = store
        store.send(.start)
        store.send(.enableRelay(relayIdentity))
        await settle()
    }

    /// Whether the relay can route to `node`'s sync destination right now.
    func relayHasPath(to node: MeshNode) -> Bool { relayHasPath(to: node.id) }

    func relayHasPath(to peer: IdentityHash) -> Bool {
        relayStore?.state.transport.reachableLearned(MeshRoot.syncDestination(for: peer)) != nil
    }

    /// Frames `node` has got through to the relay, and the relay to it, since the world began.
    func framesCarried(for node: MeshNode) -> (up: Int, down: Int) { framesCarried(named: node.name) }

    func framesCarried(for phone: LivePhone) -> (up: Int, down: Int) { framesCarried(named: phone.name) }

    private func framesCarried(named name: String) -> (up: Int, down: Int) {
        guard let line = lines[name] else { return (0, 0) }
        return (line.carriedUp, line.carriedDown)
    }

    // MARK: Running

    /// One pass: connect what is dialling, tell each end about closes, carry every frame written.
    private func carry() async -> Bool {
        var moved = false
        for name in lines.keys.sorted() {
            guard let line = lines[name] else { continue }
            // The phone closed its end, or dialled again: the relay's interface for it goes down.
            if let dial = line.connectedDial, !line.phone.isOpen || line.phone.dials != dial {
                line.slot?.drop(reason: "client closed")
                line.slot = nil
                line.connectedDial = nil
                moved = true
            }
            if line.connectedDial == nil, line.phone.isOpen {
                moved = true
                if relayStore != nil, nextSlot < relaySlots.count {
                    let slot = relaySlots[nextSlot]
                    nextSlot += 1
                    _ = line.phone.takeOut()
                    line.slot = slot
                    line.connectedDial = line.phone.dials
                    slot.deliver(.connected)
                    line.phone.deliver(.connected)
                } else {
                    if relayStore != nil {
                        Issue.record("the simulated relay ran out of connection slots (\(Self.maxConnectionsPerRelayLife))")
                    }
                    line.phone.drop(reason: "connection refused")
                }
                await Task.megaYield()
            }
            guard let slot = line.slot else { continue }
            for frame in line.phone.takeOut() {
                moved = true
                line.carriedUp += 1
                slot.deliver(.data(frame))
                await Task.megaYield()
            }
            for frame in slot.takeOut() {
                moved = true
                line.carriedDown += 1
                line.phone.deliver(.data(frame))
                await Task.megaYield()
            }
        }
        return moved
    }

    /// Run the network until nothing has moved for a while. Virtual time does not pass.
    func settle() async {
        var idle = 0
        while idle < 4 {
            await Task.megaYield()
            if await carry() {
                idle = 0
            } else {
                idle += 1
                try? await Task.sleep(for: .microseconds(400))
            }
        }
    }

    /// Let virtual time pass, `step` seconds at a time, running the network after each step.
    func advance(seconds: Int, step: Int = 1) async {
        var left = seconds
        while left > 0 {
            let now = min(step, left)
            await clock.advance(by: .seconds(now))
            await settle()
            left -= now
        }
    }

    /// Let up to `seconds` of virtual time pass, one second at a time, stopping as soon as `done`
    /// holds. Returns whether it did.
    @discardableResult
    func advance(upTo seconds: Int, until done: () -> Bool) async -> Bool {
        await settle()
        if done() { return true }
        for _ in 0..<seconds {
            await clock.advance(by: .seconds(1))
            await settle()
            if done() { return true }
        }
        return false
    }

    /// Stop every node and the relay.
    func shutDown() async {
        for node in nodes { node.store.send(.stop) }
        for phone in phones { phone.shutDown() }
        relayStore?.send(.stop)
        await settle()
    }
}

/// What a phone's `incoming()` yielded.
final class EventLog: Sendable {
    private let log = LockIsolated<[MeshEvent]>([])
    func append(_ event: MeshEvent) { log.withValue { $0.append(event) } }
    var value: [MeshEvent] { log.value }
    var records: [Data] {
        value.compactMap { if case let .recordReceived(bytes, _) = $0 { return bytes } else { return nil } }
    }
    var nudges: [(scope: SocialKernel.Scope, record: RecordID, kind: RecordKind, from: IdentityHash)] {
        value.compactMap {
            if case let .nudged(scope, record, kind, from) = $0 { return (scope, record, kind, from) }
            return nil
        }
    }
}

/// One phone running the shipping `MeshRuntime`, used through its `MeshClient.live` facade, with
/// everything its `incoming()` yielded collected in `events`.
@MainActor
final class LivePhone {
    let name: String
    let runtime: MeshRuntime
    let client: MeshClient
    let events = EventLog()
    private var listener: Task<Void, Never>?

    var identity: Identity { runtime.identity }
    var id: IdentityHash { IdentityHash(unchecked: runtime.identity.hash) }

    fileprivate init(name: String, runtime: MeshRuntime) {
        self.name = name
        self.runtime = runtime
        client = MeshClient.live(runtime: runtime)
        let stream = client.incoming()
        let events = self.events
        listener = Task { for await event in stream { events.append(event) } }
    }

    func start() { runtime.start() }
    func stop() { runtime.stop() }
    var isOnline: Bool { runtime.isOnline }
    func hasPath(to other: LivePhone) -> Bool { runtime.hasPath(to: other.id) }

    fileprivate func shutDown() {
        runtime.shutdown()
        listener?.cancel()
    }
}

/// One phone: a `MeshRoot` store dialling the world's relay, the delegates it emitted, and the Link
/// request driver wired to its delegates as `MeshRuntime` will wire it.
@MainActor
final class MeshNode {
    let name: String
    let identity = Identity()
    var id: IdentityHash { IdentityHash(unchecked: identity.hash) }
    let delegates = DelegateLog()
    let requests: MeshLinkRequests
    let store: StoreOf<MeshRoot>
    /// Answers requests on paths we serve; nil leaves them unanswered.
    var responder: (@Sendable (_ path: String, _ body: Data, _ requester: IdentityHash?) -> Data?)? {
        get { responderBox.value }
        set { responderBox.setValue(newValue) }
    }
    private let responderBox = LockIsolated<(@Sendable (String, Data, IdentityHash?) -> Data?)?>(nil)

    fileprivate init(name: String, displayName: String?, socket: SimSocket, world: MeshWorld) {
        self.name = name
        let clock = world.clock
        let requests = MeshLinkRequests(sleep: { seconds in try? await clock.sleep(for: .seconds(seconds)) })
        self.requests = requests
        let delegates = self.delegates
        let responderBox = self.responderBox
        let key = "\(MeshWorld.relay.host):\(MeshWorld.relay.port)"
        store = Store(initialState: MeshRoot.State(identity: identity, relays: [MeshWorld.relay], displayName: displayName)) {
            MeshRoot()
            Reduce<MeshRoot.State, MeshRoot.Action> { _, action in
                guard case let .delegate(delegate) = action else { return .none }
                delegates.append(delegate)
                if case let .requestReceived(linkID, requestID, path, body, requester) = delegate,
                   let answer = responderBox.value?(path, body, requester) {
                    return .send(.sendResponse(linkID: linkID, requestID: requestID, body: answer))
                }
                if let follow = requests.handle(delegate) { return .send(follow) }
                return .none
            }
        } withDependencies: { values in
            world.applyClocks(&values)
            values.tcpConnectionPool = TCPConnectionPool(connection: { asked in
                asked == key ? socket.connection : SimSocket.dead
            })
        }
    }

    func start() { store.send(.start) }
    func stop() { store.send(.stop) }
    var isOnline: Bool { store.state.isOnline }
    func hasPath(to other: MeshNode) -> Bool { store.state.hasReachablePath(to: other.id) }
    var openLinks: Int { store.state.endpoint.links.count }

    func send(_ plaintext: Data, to other: MeshNode) {
        store.send(.sendPacket(to: other.id, plaintext: plaintext))
    }

    /// A pull, as `MeshClient.live` will make it: open, identify, request, await, close.
    func request(path: String = SocialConfig.syncRequestPath, body: Data, to other: MeshNode,
                 timeout: Double = 20, identify: Bool = true) async throws -> Data {
        let store = self.store
        return try await requests.request(path: path, body: body, to: other.id, timeout: timeout,
                                          identify: identify) { action in
            store.send(action)
        }
    }
}

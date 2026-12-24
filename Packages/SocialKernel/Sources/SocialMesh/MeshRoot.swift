import Foundation
import ComposableArchitecture
import ReTiCA
import ReTiCANode
import ReTiCAInterfaces
import ReTiCATransport
import SocialKernel
import SocialNotify
import os

/// The reducer bridging ReTiCA's `TransportEndpoint` to ReticaSocial. Adapted from Nbhd's
/// `NbhdMesh/MeshClientLive.swift` (`MeshRoot`), which wraps `LXMFNode`; ReticaSocial has no LXMF,
/// so this wraps the endpoint directly and never registers `lxmf.delivery`.
///
/// What it adds over the bare endpoint:
/// - our one destination, `<identity>.reticasocial.sync`, registered once (`.start` or the first
///   connect, whichever comes first) and announced on every connect, at most once per
///   `reannounceMinInterval` with ONE trailing announce for connects inside the window; immediately
///   when the node comes back online (offline → online, or a relay's TCP client reconnecting);
/// - single packets to a peer's sync destination, queued (at most `maxPendingPerDestination`,
///   newest kept) while no usable path is known, the path requested, and flushed in order when it is
///   learned; a packet sent with a receipt token asks for a delivery proof (`.delegate(.delivered)`);
/// - a proof for every packet that reaches our sync destination (`proveSinglePacket`), so senders
///   learn it arrived;
/// - an announce filter: only an announce of a peer's own `reticasocial.sync` is a peer
///   (`SocialSyncDestination.reachablePeer`); the same identity's `lxmf.delivery` is not;
/// - Link verbs for pulls: open a Link to a peer's sync destination (waiting for a path if needed),
///   identify, send a request with an opaque body (msgpack `.bin` wrapped, as ReTiCA's request
///   channel is MessagePack), and on the serving side surface an incoming request with the
///   requester's identity when it identified. An outbound link nobody waits for any more is closed.
///
/// Everything the host needs comes out as `.delegate` actions; the host observes them (the live
/// runtime with a `Reduce` after this one, tests through `TestStore.receive`).
///
/// The endpoint is reduced explicitly (not through `Scope`) so the connected-interface set can be
/// compared before and after each endpoint action: that is how online/offline transitions and a
/// relay reconnect are detected.
@Reducer
public struct MeshRoot {
    /// Packets kept per pathless destination while its path request is outstanding (newest kept).
    public static let maxPendingPerDestination = MeshClient.pathlessQueueDepth
    /// Minimum spacing between our announces (a burst of connects must not become an announce storm).
    public static let reannounceMinInterval: Duration = .seconds(5)
    /// Request paths this node serves. A request on any other path is not surfaced.
    public static let servedPaths: [String] = [SocialConfig.syncRequestPath]

    /// The `reticasocial.sync` destination hash of `peer`.
    public static func syncDestination(for peer: IdentityHash) -> Data {
        SocialSyncDestination.hash(forIdentityHash: peer.bytes)
    }

    private enum CancelID { case trailingAnnounce }

    /// A MONOTONIC instant of the injected `continuousClock`, type-erased so it can live in
    /// `Equatable` state (copied from Nbhd). The announce window is measured on it, never on wall
    /// time: a backward wall-clock step would otherwise stretch the window.
    public struct MonotonicStamp: Equatable {
        let instant: any InstantProtocol<Duration>

        /// Time elapsed from this stamp to `now`; nil if `now` is from a different clock type.
        func elapsed(to now: any InstantProtocol<Duration>) -> Duration? {
            func open<I: InstantProtocol<Duration>>(_ start: I) -> Duration? {
                (now as? I).map { start.duration(to: $0) }
            }
            return open(instant)
        }

        public static func == (lhs: Self, rhs: Self) -> Bool { lhs.elapsed(to: rhs.instant) == .zero }
    }

    @ObservableState
    public struct State: Equatable {
        /// Our identity: owns the sync destination and is what `.identify` presents.
        public var identity: Identity
        public var endpoint: TransportEndpoint.State
        /// Our registered `reticasocial.sync` destination hash; nil until registered.
        public var syncHash: Data?
        /// Packets awaiting a usable path, keyed by the peer's sync destination hash, oldest first.
        public var pendingByDestination: [Data: [Data]]
        /// The last packets handed to the router per destination (bounded like the queue). A
        /// `.sendFailed` names only the destination, so this is what lets a packet that raced an
        /// interface drop be queued again instead of lost.
        public var sentByDestination: [Data: [Data]]
        /// UTF-8 display name carried as our announce's app data.
        public var announceAppData: Data?
        /// When we last announced, on the monotonic clock; nil = never.
        public var lastAnnounceAt: MonotonicStamp?
        /// One trailing announce is scheduled for the end of the current window.
        public var trailingAnnounceScheduled: Bool
        /// Outbound link opens someone still waits for, per destination: one ticket per open, oldest
        /// first. A link that establishes consumes the oldest opened ticket; one that establishes
        /// with none left is closed (an orphan of a request that timed out). Tickets, not a count,
        /// so that an `abandonLink` arriving after its open's link already came up (and consumed the
        /// ticket) is a no-op instead of taking a newer request's place: with a count, two pulls to
        /// one peer could decrement twice and the newer pull's link was closed as an orphan.
        public var awaitedLinks: [Data: [UUID]]
        /// Of `awaitedLinks`, the opens parked until a usable path to the destination is learned.
        public var parkedLinkOpens: [Data: [UUID]]
        /// Links whose request was sent raw (`sendRawRequest`): their response is surfaced as is,
        /// not unwrapped from a msgpack `.bin`.
        public var rawResponseLinks: Set<Data>
        /// The receipt token of each packet still queued or recently sent (keyed by its plaintext),
        /// so a packet flushed or requeued later still asks for its proof. Pruned to the packets in
        /// `pendingByDestination` and `sentByDestination`.
        public var receiptTokens: [Data: Data] = [:]

        public init(identity: Identity,
                    endpoint: TransportEndpoint.State = TransportEndpoint.State(),
                    syncHash: Data? = nil,
                    pendingByDestination: [Data: [Data]] = [:],
                    sentByDestination: [Data: [Data]] = [:],
                    announceAppData: Data? = nil) {
            self.identity = identity
            self.endpoint = endpoint
            self.syncHash = syncHash
            self.pendingByDestination = pendingByDestination
            self.sentByDestination = sentByDestination
            self.announceAppData = announceAppData
            self.lastAnnounceAt = nil
            self.trailingAnnounceScheduled = false
            self.awaitedLinks = [:]
            self.parkedLinkOpens = [:]
            self.rawResponseLinks = []
        }

        /// A node dialling every ENABLED relay in `relays` (duplicates by `host:port` dropped, order
        /// kept), each as its own TCP-client slot over the one shared router.
        public init(identity: Identity, relays: [MeshRelay], displayName: String? = nil) {
            var seen = Set<String>()
            let dialled = relays.filter { $0.enabled && seen.insert($0.id).inserted }
            let clients = IdentifiedArrayOf<TCPEndpoint.State>(uniqueElements: dialled.map {
                TCPEndpoint.State(host: $0.host, port: $0.port, reconnectOnDrop: true, interfaceID: $0.interfaceID)
            })
            self.init(identity: identity, endpoint: TransportEndpoint.State(tcpClients: clients),
                      announceAppData: displayName.map { Data($0.utf8) })
        }

        /// At least one interface is connected.
        public var isOnline: Bool { !endpoint.interfaces.isEmpty }

        /// A path to `peer`'s sync destination usable NOW: learned AND on a connected interface.
        public func hasReachablePath(to peer: IdentityHash) -> Bool {
            endpoint.transport.reachableLearned(MeshRoot.syncDestination(for: peer)) != nil
        }

        mutating func enqueue(_ packets: [Data], for destination: Data) {
            var queue = pendingByDestination[destination] ?? []
            for bytes in packets where !queue.contains(bytes) { queue.append(bytes) }
            pendingByDestination[destination] = Array(queue.suffix(MeshRoot.maxPendingPerDestination))
        }

        mutating func recordSent(_ bytes: Data, to destination: Data) {
            var sent = sentByDestination[destination] ?? []
            sent.removeAll { $0 == bytes }
            sent.append(bytes)
            sentByDestination[destination] = Array(sent.suffix(MeshRoot.maxPendingPerDestination))
        }

        /// Forget the tokens of packets no longer queued or remembered as sent.
        mutating func pruneReceiptTokens() {
            guard !receiptTokens.isEmpty else { return }
            let live = Set(pendingByDestination.values.joined()).union(sentByDestination.values.joined())
            receiptTokens = receiptTokens.filter { live.contains($0.key) }
        }
    }

    public enum Action: Equatable {
        /// Register our sync destination (once) and start every interface driver.
        case start
        /// Stop every driver (the hub sees the socket close). Outstanding link opens are forgotten.
        case stop
        /// One single packet to `peer`'s sync destination: sent now if a usable path is known,
        /// otherwise queued and the path requested. With a `receiptToken` the packet asks for a
        /// delivery proof, reported as `.delegate(.delivered(token:))` when the recipient proves it.
        case sendPacket(to: IdentityHash, plaintext: Data, receiptToken: Data? = nil)
        /// Set the display name our announces carry and announce (rate-limited) when online.
        case announce(String?)
        /// Ask the network for a path to `peer`'s sync destination.
        case requestPath(to: IdentityHash)

        /// Open a Link to `destination` (a peer's sync destination, or any destination hash such as
        /// a push hub's), under `ticket`, a value unique to this open. With no usable path the open
        /// is parked, the path requested, and the link opened when it is learned. Ends in
        /// `.linkEstablished` or `.linkFailed` naming the destination, unless `.abandonLink` comes
        /// first.
        case openLink(destination: Data, ticket: UUID)
        /// The opener of the open under `ticket` gave up (timeout, cancellation, failure): a parked
        /// open is dropped and no link that establishes later is handed out for it. A no-op when a
        /// link or failure already settled that ticket.
        case abandonLink(destination: Data, ticket: UUID)
        /// Prove our identity to the far end of `linkID`.
        case identify(linkID: Data)
        /// Send a request on `linkID`; `body` is wrapped as a msgpack `.bin`.
        case sendRequest(linkID: Data, path: String, body: Data)
        /// Send a request on `linkID` with `data` as is (already MessagePack, e.g. a push hub's map);
        /// the response is surfaced as is too, not unwrapped.
        case sendRawRequest(linkID: Data, path: String, data: Data)
        /// Answer a `.requestReceived`; `body` is wrapped as a msgpack `.bin`.
        case sendResponse(linkID: Data, requestID: Data, body: Data)
        /// Ask the far end of `linkID` for `blob`, which `record` refers to (`BlobWire`). The reply
        /// comes back as `.responseReceived` with the raw msgpack `uint`.
        case sendBlobRequest(linkID: Data, blob: Data, record: RecordID)
        /// Answer a `.blobRequested` with `BlobWire.refused`, `BlobWire.busy` or the blob's size.
        case sendBlobReply(linkID: Data, requestID: Data, value: UInt64)
        /// Send `data` as a Resource on `linkID` (the bytes of a blob just offered there).
        case sendResource(linkID: Data, data: Data)
        case closeLink(linkID: Data)

        /// The trailing announce's window ended.
        case trailingAnnounceDue
        case endpoint(TransportEndpoint.Action)
        case delegate(Delegate)

        @CasePathable
        public enum Delegate: Equatable, Sendable {
            /// A single packet addressed to our sync destination (decrypted plaintext).
            case packet(Data)
            /// The recipient proved the packet sent with `token` (`sendPacket(receiptToken:)`).
            case delivered(token: Data)
            /// A peer's own `reticasocial.sync` announce arrived (its identity hash).
            case peerReachable(IdentityHash)
            /// The node went from no connected interface to at least one.
            case online
            /// The node lost its last connected interface.
            case offline
            /// An outbound link someone waited for is up.
            case linkEstablished(linkID: Data, destination: Data)
            /// An outbound link someone waited for could not be established.
            case linkFailed(destination: Data)
            /// The response to the request on `linkID`, unwrapped (as is for a raw request).
            case responseReceived(linkID: Data, body: Data)
            /// The request on `linkID` failed (or its response was not a msgpack `.bin`).
            case requestFailed(linkID: Data)
            case linkClosed(linkID: Data)
            /// A request on a link to our sync destination, on a path in `servedPaths`. `requester`
            /// is the identity the far end identified as, nil when it never identified. Answer with
            /// `.sendResponse(linkID:requestID:body:)`.
            case requestReceived(linkID: Data, requestID: Data, path: String, body: Data, requester: IdentityHash?)
            /// A blob request (`BlobWire.path`) on a link to our sync destination. `requester` as for
            /// `requestReceived`. Answer with `.sendBlobReply`, then `.sendResource` after a size.
            case blobRequested(linkID: Data, requestID: Data, blob: Data, record: RecordID, requester: IdentityHash?)
            /// A Resource event on some link (a blob arriving for a fetch, or one we are sending).
            case blobResource(BlobResourceSignal)
        }
    }

    @Dependency(\.continuousClock) var clock
    @Dependency(\.networkStampPolicy) var networkStampPolicy
    @Dependency(\.destinationStampStore) var destinationStampStore

    static let log = Logger(subsystem: SocialConfig.bundleID, category: "mesh")

    public init() {}

    private var monotonicNow: MonotonicStamp { MonotonicStamp(instant: clock.now) }

    public var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {
            case .start:
                // Stamp what we send (`NetworkStampPolicy`), set before the endpoint starts below.
                if networkStampPolicy.stampsWhatWeSend {
                    state.endpoint.transport.stampDestinations = true
                    state.endpoint.transport.stampPathRequests = true
                    state.endpoint.linkPlane.alwaysStampLinkRequests = true
                }
                // Our announce's saved stamp reaches Transport before any interface can come up and
                // announce: an announce made before it is back would start a search for one we have.
                return .concatenate(register(&state), rehydrateDestinationStamp(state),
                                    .send(.endpoint(.start)))

            case .stop:
                state.awaitedLinks = [:]
                state.parkedLinkOpens = [:]
                state.rawResponseLinks = []
                state.trailingAnnounceScheduled = false
                return .merge(.cancel(id: CancelID.trailingAnnounce), .send(.endpoint(.stop)))

            case let .sendPacket(peer, plaintext, token):
                let destination = MeshRoot.syncDestination(for: peer)
                if let token { state.receiptTokens[plaintext] = token }
                // Send only when the router will transmit: a learned path on a CONNECTED interface.
                // A learned entry outlives its interface; sending then fails. Otherwise queue it.
                if state.endpoint.transport.reachableLearned(destination) != nil {
                    state.recordSent(plaintext, to: destination)
                    state.pruneReceiptTokens()
                    return .send(.endpoint(.send(destinationHash: destination, plaintext: plaintext, receiptToken: token)))
                }
                state.enqueue([plaintext], for: destination)
                state.pruneReceiptTokens()
                return .send(.endpoint(.requestPath(destinationHash: destination)))

            case let .announce(name):
                state.announceAppData = name.map { Data($0.utf8) }
                guard state.isOnline, state.syncHash != nil else { return .none }
                return reannounce(immediate: false, state: &state)

            case let .requestPath(peer):
                return .send(.endpoint(.requestPath(destinationHash: MeshRoot.syncDestination(for: peer))))

            case let .openLink(destination, ticket):
                state.awaitedLinks[destination, default: []].append(ticket)
                if state.endpoint.transport.reachableLearned(destination) != nil {
                    return .send(.endpoint(.openLink(destinationHash: destination)))
                }
                state.parkedLinkOpens[destination, default: []].append(ticket)
                return .send(.endpoint(.requestPath(destinationHash: destination)))

            case let .abandonLink(destination, ticket):
                remove(ticket, from: &state.awaitedLinks, destination)
                remove(ticket, from: &state.parkedLinkOpens, destination)
                return .none

            case let .identify(linkID):
                return .send(.endpoint(.identifyOverLink(linkID: linkID, identity: state.identity)))

            case let .sendRequest(linkID, path, body):
                return .send(.endpoint(.sendRequestOverLink(linkID: linkID, path: path, data: msgpackWrap(body))))

            case let .sendRawRequest(linkID, path, data):
                state.rawResponseLinks.insert(linkID)
                return .send(.endpoint(.sendRequestOverLink(linkID: linkID, path: path, data: data)))

            case let .sendResponse(linkID, requestID, body):
                return .send(.endpoint(.sendResponseOverLink(linkID: linkID, requestID: requestID, data: msgpackWrap(body))))

            case let .sendBlobRequest(linkID, blob, record):
                // The reply is a bare msgpack `uint`, not a `.bin`: surface it as is.
                state.rawResponseLinks.insert(linkID)
                return .send(.endpoint(.sendRequestOverLink(
                    linkID: linkID, path: BlobWire.path, data: BlobWire.encodeRequest(blob: blob, record: record))))

            case let .sendBlobReply(linkID, requestID, value):
                return .send(.endpoint(.sendResponseOverLink(linkID: linkID, requestID: requestID,
                                                             data: BlobWire.encodeReply(value))))

            case let .sendResource(linkID, data):
                return .send(.endpoint(.sendResourceOverLink(linkID: linkID, data: data)))

            case let .closeLink(linkID):
                return .send(.endpoint(.closeLink(linkID: linkID)))

            case .trailingAnnounceDue:
                state.trailingAnnounceScheduled = false
                // Offline by now: the next connect announces (the window has elapsed by then).
                guard state.isOnline, let ours = state.syncHash else { return .none }
                state.lastAnnounceAt = monotonicNow
                return announce(ours, state: state)

            case let .endpoint(endpointAction):
                return reduceEndpoint(endpointAction, state: &state)

            case .delegate:
                return .none
            }
        }
    }

    // MARK: - Endpoint

    private func reduceEndpoint(_ endpointAction: TransportEndpoint.Action, state: inout State) -> Effect<Action> {
        let interfacesBefore = state.endpoint.interfaces
        let wasOnline = !interfacesBefore.isEmpty
        // The endpoint's own effects may be long-running (a socket's event stream), so they are
        // merged; ours are sends that must keep their order (register before announce, queued
        // packets in order), so they are concatenated.
        let endpointEffect = TransportEndpoint().reduce(into: &state.endpoint, action: endpointAction)
            .map(Action.endpoint)
        var effects: [Effect<Action>] = []
        var trailing: Effect<Action> = .none

        switch endpointAction {
        case let .delegate(.messageReceived(destination, plaintext, packetHash, interfaceID)):
            // Ours only; anything else that reached a local destination is not ReticaSocial's.
            if let ours = state.syncHash, destination == ours {
                effects.append(.send(.delegate(.packet(plaintext))))
                // Prove it, so the sender's outbox can let the row go (ReTiCA proves nothing on its
                // own; LXMFNode does the same for lxmf.delivery). A pushed packet's interface may
                // not be registered: ReTiCA then drops the proof, and the sender stopped waiting
                // long ago anyway.
                effects.append(.send(.endpoint(.proveSinglePacket(
                    packetHash: packetHash, interfaceID: interfaceID, identity: state.identity))))
            }

        case let .delegate(.singlePacketDelivered(token)):
            effects.append(.send(.delegate(.delivered(token: token))))

        case let .delegate(.announceReceived(destination, _, _, _)):
            // Every announce on the network lands here. Only a peer's own `reticasocial.sync`
            // announce is a peer (never its `lxmf.delivery`, never ourselves).
            if let peerBytes = SocialSyncDestination.reachablePeer(
                announcedHash: destination,
                identityHash: state.endpoint.learned[destination]?.identity.hash),
               peerBytes != state.identity.hash,
               let peer = IdentityHash(peerBytes) {
                effects.append(.send(.delegate(.peerReachable(peer))))
            }

        case let .delegate(.pathLearned(destination, _)), let .delegate(.pathConfirmed(destination, _)):
            // A path response for a route we held on a gone interface comes as `pathConfirmed`
            // (the route moved): flush on either, once the path is usable.
            effects.append(flush(destination, state: &state))

        case let .delegate(.sendFailed(destination, reason)):
            // A packet that raced an interface drop: queue what we just sent there again and ask
            // for the path; `pathLearned` flushes it.
            guard reason == .notLearned || reason == .interfaceUnavailable,
                  let sent = state.sentByDestination.removeValue(forKey: destination) else { break }
            state.enqueue(sent, for: destination)
            state.pruneReceiptTokens()
            effects.append(.send(.endpoint(.requestPath(destinationHash: destination))))

        case let .transport(.interfaceConnected(interfaceID, _)):
            // Every interface-up re-announces (what just came up has never heard us; a restarted
            // relay has no path to us), rate-limited — except coming back online or a relay's TCP
            // client reconnecting, which announce at once: peers' packets to us are dropped at the
            // relay until it hears us again.
            guard state.isOnline else { break }
            effects.append(register(&state))
            guard state.syncHash != nil else { break }
            let relayReconnected = state.endpoint.tcpClients[id: interfaceID] != nil
                && interfacesBefore[interfaceID] == nil
            let backOnline = !wasOnline || relayReconnected
            if backOnline {
                effects.append(reannounce(immediate: true, state: &state))
                // Re-ask the paths queued packets and parked links wait on.
                let waiting = Set(state.pendingByDestination.keys).union(state.parkedLinkOpens.keys)
                effects += waiting.sorted { $0.lexicographicallyPrecedes($1) }.map {
                    .send(.endpoint(.requestPath(destinationHash: $0)))
                }
            } else {
                // May be a trailing announce's sleep: merged, so it never holds up anything else.
                trailing = reannounce(immediate: false, state: &state)
            }

        case let .delegate(.linkEstablished(linkID, destination)):
            // Inbound links to our own destination are the serving side: never ours to close.
            guard destination != state.syncHash else { break }
            if settleOldestOpen(&state, destination) {
                effects.append(.send(.delegate(.linkEstablished(linkID: linkID, destination: destination))))
            } else {
                // Nobody waits for it (its request timed out): close it rather than keep it alive.
                effects.append(.send(.endpoint(.closeLink(linkID: linkID))))
            }

        case let .delegate(.linkFailed(destination, _)):
            if settleOldestOpen(&state, destination) {
                effects.append(.send(.delegate(.linkFailed(destination: destination))))
            }

        case let .delegate(.responseReceived(linkID, _, data)):
            if state.rawResponseLinks.contains(linkID) {
                effects.append(.send(.delegate(.responseReceived(linkID: linkID, body: data))))
            } else if let body = msgpackUnwrap(data) {
                effects.append(.send(.delegate(.responseReceived(linkID: linkID, body: body))))
            } else {
                effects.append(.send(.delegate(.requestFailed(linkID: linkID))))
            }

        case let .delegate(.destinationStampGenerated(destination, stamp, value)):
            // Mined once per destination (an identity's first launch, or after a stamp stopped
            // fitting). The time it took is the gap between this line and the `announce held` line
            // before it in the device log. `reticasocial.sync` is our only announcing destination.
            guard destination == SocialSyncDestination.hash(forIdentityHash: state.identity.hash) else { break }
            destinationStampStore.save(destination, stamp)
            MeshRoot.log.notice("destination stamp mined for \(destination.prefix(4).map { String(format: "%02x", $0) }.joined(), privacy: .public): value \(value, privacy: .public), saved")

        case let .delegate(.requestFailed(linkID, _)):
            effects.append(.send(.delegate(.requestFailed(linkID: linkID))))

        case let .delegate(.linkClosed(linkID, _)):
            state.rawResponseLinks.remove(linkID)
            effects.append(.send(.delegate(.linkClosed(linkID: linkID))))

        case let .delegate(.requestReceived(linkID, requestID, pathHash, data)):
            // Served only on links to our own sync destination, and only on a path we serve.
            guard let ours = state.syncHash,
                  let link = state.endpoint.links.first(where: { $0.linkID == linkID }),
                  link.destinationHash == ours
            else { break }
            let requester = link.remoteIdentity.flatMap { IdentityHash($0.hash) }
            if pathHash == MeshRoot.pathHash(BlobWire.path) {
                // A blob fetch. A malformed one is refused at once rather than left to time out.
                guard let (blob, record) = BlobWire.decodeRequest(data) else {
                    effects.append(.send(.endpoint(.sendResponseOverLink(
                        linkID: linkID, requestID: requestID, data: BlobWire.encodeReply(BlobWire.refused)))))
                    break
                }
                effects.append(.send(.delegate(.blobRequested(
                    linkID: linkID, requestID: requestID, blob: blob, record: record, requester: requester))))
                break
            }
            guard let path = MeshRoot.servedPaths.first(where: { MeshRoot.pathHash($0) == pathHash }),
                  let body = msgpackUnwrap(data)
            else { break }
            effects.append(.send(.delegate(.requestReceived(
                linkID: linkID, requestID: requestID, path: path, body: body, requester: requester))))

        case let .delegate(delegate):
            // Resource events (a blob arriving, or one of ours going out) go to whoever runs blob
            // transfers. A Link response's own Resource never shows here: ReTiCA delivers it as the
            // response.
            if let signal = BlobResourceSignal(delegate) {
                effects.append(.send(.delegate(.blobResource(signal))))
            }

        default:
            break
        }

        let isOnline = state.isOnline
        if !wasOnline, isOnline {
            effects.append(.send(.delegate(.online)))
        } else if wasOnline, !isOnline {
            effects.append(.send(.delegate(.offline)))
        }
        return .merge(endpointEffect, .concatenate(effects), trailing)
    }

    // MARK: - Helpers

    /// Register our sync destination unless it already is.
    private func register(_ state: inout State) -> Effect<Action> {
        guard state.syncHash == nil,
              let destination = Destination(kind: .single, direction: .in,
                                            appName: SocialConfig.appName, aspects: SocialConfig.aspects,
                                            identity: state.identity)
        else { return .none }
        state.syncHash = destination.hash
        return .send(.endpoint(.registerLocalDestination(destination)))
    }

    /// `.rehydrateDestinationStamp` for our sync destination when a stamp for it was saved. Without
    /// one, its first announce mines it and waits for it, which the log line here dates.
    private func rehydrateDestinationStamp(_ state: State) -> Effect<Action> {
        let ours = SocialSyncDestination.hash(forIdentityHash: state.identity.hash)
        guard let stamp = destinationStampStore.load(ours) else {
            if networkStampPolicy.stampsWhatWeSend {
                MeshRoot.log.notice("announce held: no saved destination stamp, mining one at the first announce")
            }
            return .none
        }
        return .send(.endpoint(.rehydrateDestinationStamp(destinationHash: ours, stamp: stamp)))
    }

    /// Announce now if `immediate` or the window since the last announce has elapsed; otherwise
    /// schedule (once) a trailing announce at the window's end. An immediate announce supersedes a
    /// pending trailing one.
    private func reannounce(immediate: Bool, state: inout State) -> Effect<Action> {
        guard let ours = state.syncHash else { return .none }
        let now = monotonicNow
        if !immediate, let last = state.lastAnnounceAt, let elapsed = last.elapsed(to: now.instant) {
            let remaining = min(MeshRoot.reannounceMinInterval - max(elapsed, .zero), MeshRoot.reannounceMinInterval)
            if remaining > .zero {
                guard !state.trailingAnnounceScheduled else { return .none }
                state.trailingAnnounceScheduled = true
                return .run { [clock] send in
                    try await clock.sleep(for: remaining)
                    await send(.trailingAnnounceDue)
                }
                .cancellable(id: CancelID.trailingAnnounce, cancelInFlight: true)
            }
        }
        state.lastAnnounceAt = now
        state.trailingAnnounceScheduled = false
        return .merge(.cancel(id: CancelID.trailingAnnounce), announce(ours, state: state))
    }

    private func announce(_ ours: Data, state: State) -> Effect<Action> {
        .send(.endpoint(.announce(destinationHash: ours, appData: state.announceAppData)))
    }

    /// Send what waits on `destination` (queued packets in order, parked link opens) once its path
    /// is usable.
    private func flush(_ destination: Data, state: inout State) -> Effect<Action> {
        guard state.endpoint.transport.reachableLearned(destination) != nil else { return .none }
        var effects: [Effect<Action>] = []
        if let queued = state.pendingByDestination.removeValue(forKey: destination) {
            for bytes in queued {
                state.recordSent(bytes, to: destination)
                effects.append(.send(.endpoint(.send(destinationHash: destination, plaintext: bytes,
                                                     receiptToken: state.receiptTokens[bytes]))))            }
            state.pruneReceiptTokens()
        }
        if let parked = state.parkedLinkOpens.removeValue(forKey: destination) {
            effects += parked.map { _ in .send(.endpoint(.openLink(destinationHash: destination))) }
        }
        return .concatenate(effects)
    }

    /// A link to `destination` came up or failed: settle the oldest awaited open that was actually
    /// opened (a parked one has no link in flight). False when none is awaited.
    private func settleOldestOpen(_ state: inout State, _ destination: Data) -> Bool {
        guard var tickets = state.awaitedLinks[destination], !tickets.isEmpty else { return false }
        let parked = Set(state.parkedLinkOpens[destination] ?? [])
        let index = tickets.firstIndex { !parked.contains($0) } ?? tickets.startIndex
        let ticket = tickets.remove(at: index)
        state.awaitedLinks[destination] = tickets.isEmpty ? nil : tickets
        remove(ticket, from: &state.parkedLinkOpens, destination)
        return true
    }

    private func remove(_ ticket: UUID, from tickets: inout [Data: [UUID]], _ key: Data) {
        guard var list = tickets[key] else { return }
        list.removeAll { $0 == ticket }
        tickets[key] = list.isEmpty ? nil : list
    }

    static func pathHash(_ path: String) -> Data {
        Data(Crypto.truncatedHash(Data(path.utf8)))
    }
}

extension MeshRelay {
    /// The TCP-client interface id for this relay inside the one endpoint (Nbhd's scheme).
    public var interfaceID: InterfaceID { InterfaceID("tcp:\(host):\(port)") }
}

/// ReTiCA's Link request/response treats payloads as MessagePack values. Opaque app bytes travel
/// as a msgpack `.bin` so they survive its decode/encode round-trip (Nbhd's `msgpackWrap`).
func msgpackWrap(_ data: Data) -> Data { MsgPack.encode(.bin(data)) }

/// The bytes of a msgpack `.bin`; nil for anything else.
func msgpackUnwrap(_ data: Data) -> Data? {
    if case let .bin(raw)? = MsgPack.decodeValue(data) { return raw }
    return nil
}

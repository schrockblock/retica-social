import Foundation
import ComposableArchitecture
import ReTiCA
import ReTiCANode
import ReTiCAInterfaces
import ReTiCATransport
import SocialKernel
import SocialNotify

/// The outer edges of the live client: the wire and the clocks, and nothing between them. The app
/// passes `.live`; a scenario harness replaces these and runs everything else as shipped. Copied
/// from Nbhd's `NbhdMesh/MeshClientLive.swift` (`MeshEdges`).
public struct MeshEdges: Sendable {
    /// Applied to the runtime's dependencies after the live defaults: the sockets
    /// (`tcpConnectionPool`), ReTiCA's clocks (`continuousClock`, `date`, `transportDate`).
    public var dependencies: @Sendable (inout DependencyValues) -> Void
    /// How the client's own waits elapse: a pull's or hub request's timeout.
    public var sleep: @Sendable (Duration) async -> Void

    public init(dependencies: @escaping @Sendable (inout DependencyValues) -> Void,
                sleep: @escaping @Sendable (Duration) async -> Void) {
        self.dependencies = dependencies
        self.sleep = sleep
    }

    public static let live = MeshEdges(dependencies: { _ in }, sleep: { try? await Task.sleep(for: $0) })
}

/// Why a runtime call failed before reaching the network.
public enum MeshRuntimeError: Error, Equatable, Sendable {
    /// The runtime is stopped (backgrounded or shut down): no pull can be made.
    case stopped
}

/// What the delegate router needs for blob transfers: the fetches awaiting a Resource, the links a
/// blob is going out on, and the app's provider.
struct BlobPlumbing: Sendable {
    let receiver: BlobReceiveCorrelator
    let sends: BlobSendLedger
    let provider: LockIsolated<MeshRuntime.BlobProvider?>
}

/// Fans `MeshEvent`s out to every `subscribe()`r. Events emitted while nobody is subscribed are
/// kept (up to `backlogLimit`, newest kept) and handed to the next subscriber, so a `.transportOnline`
/// that beats `SyncFeature`'s subscription is not lost.
final class MeshEventHub: Sendable {
    static let backlogLimit = 256

    private struct State {
        var subscribers: [UUID: AsyncStream<MeshEvent>.Continuation] = [:]
        var backlog: [MeshEvent] = []
    }
    private let state = LockIsolated(State())

    func subscribe() -> AsyncStream<MeshEvent> {
        let (stream, continuation) = AsyncStream<MeshEvent>.makeStream()
        let id = UUID()
        let state = self.state
        continuation.onTermination = { _ in
            state.withValue { _ = $0.subscribers.removeValue(forKey: id) }
        }
        state.withValue {
            for event in $0.backlog { continuation.yield(event) }
            $0.backlog = []
            $0.subscribers[id] = continuation
        }
        return stream
    }

    func emit(_ event: MeshEvent) {
        state.withValue {
            if $0.subscribers.isEmpty {
                $0.backlog.append(event)
                if $0.backlog.count > Self.backlogLimit { $0.backlog.removeFirst($0.backlog.count - Self.backlogLimit) }
            } else {
                for continuation in $0.subscribers.values { continuation.yield(event) }
            }
        }
    }

    var subscriberCount: Int { state.value.subscribers.count }
}

/// Owns a long-lived `Store<MeshRoot>` (one ReTiCA endpoint dialling the configured relays) and
/// exposes what `MeshClient.live` needs. Adapted from Nbhd's `MeshRuntime`.
///
/// Lifecycle: built stopped. `start()` registers `reticasocial.sync`, dials, and announces on
/// connect; `stop()` closes the sockets (the hub sees them close) and fails every pull in flight.
/// Both are idempotent and may alternate any number of times (foreground / background).
@MainActor
public final class MeshRuntime {
    public typealias Responder = @Sendable (SyncRequest, _ requester: IdentityHash?) async -> SyncReply
    public typealias BlobProvider = @Sendable (_ blob: BlobID, _ record: RecordID,
                                               _ requester: IdentityHash?) async -> BlobAnswer

    /// A pull's (and a hub request's, and a blob request's) timeout per phase (link, then response),
    /// in seconds.
    public nonisolated static let requestTimeout: Double = 20
    /// The interface a pushed packet is credited to when no relay slot exists.
    nonisolated static let pushFallbackInterface = InterfaceID("push")
    /// Pushed packets kept while stopped, until the next `start()`.
    nonisolated static let maxPendingPushed = 64

    public nonisolated let identity: Identity
    let store: StoreOf<MeshRoot>
    nonisolated let requests: MeshLinkRequests
    nonisolated let hub = MeshEventHub()
    private nonisolated let responder = LockIsolated<Responder?>(nil)
    // Blob transfer (photos): fetches awaiting a Resource, the links we are sending one on, and the
    // app's provider (nil until `serveBlobs`: every request is then refused).
    nonisolated let blobReceiver: BlobReceiveCorrelator
    nonisolated let blobSends: BlobSendLedger
    private nonisolated let blobProvider = LockIsolated<BlobProvider?>(nil)
    private var pendingPushed: [Data] = []
    public private(set) var isStarted = false

    /// - Parameters:
    ///   - keyFor: a sender's 64-byte public key, for verifying its nudges (the people the app
    ///     knows). When it returns nil the key ReTiCA learned from that sender's announce is used.
    ///   - maxBlobSends: blobs sent at once, across all links; a request beyond that is answered
    ///     busy. A transfer takes time on the wire, so this is where the limit holds for real.
    ///   - edges: the sockets and clocks; the app passes `.live` (the default).
    public init(identity: Identity, relays: [MeshRelay], displayName: String? = nil,
                keyFor: @escaping @Sendable (IdentityHash) -> Data? = { _ in nil },
                maxBlobSends: Int = MediaLimits.standard.maxServing,
                edges: MeshEdges = .live) {
        self.identity = identity
        let sleep = edges.sleep
        let requests = MeshLinkRequests(sleep: { seconds in await sleep(.seconds(seconds)) })
        self.requests = requests
        let blobReceiver = BlobReceiveCorrelator(sleep: { seconds in await sleep(.seconds(seconds)) })
        self.blobReceiver = blobReceiver
        let blobSends = BlobSendLedger(maxSends: maxBlobSends)
        self.blobSends = blobSends
        let blobProvider = self.blobProvider
        let hub = self.hub
        let responder = self.responder
        // A FRESH pool per runtime (Nbhd's MeshClientLive comment): `TCPConnectionPool.liveValue` is
        // computed, so each evaluation is a new pool. Without it two runtimes in one process share
        // swift-dependencies' cached pool, and dialling one relay from both closes each other's socket.
        store = Store(initialState: MeshRoot.State(identity: identity, relays: relays, displayName: displayName)) {
            MeshRoot()
            Reduce<MeshRoot.State, MeshRoot.Action> { state, action in
                guard case let .delegate(delegate) = action else { return .none }
                return MeshRuntime.route(delegate, state: state, requests: requests, hub: hub,
                                         responder: responder, keyFor: keyFor,
                                         blobs: BlobPlumbing(receiver: blobReceiver, sends: blobSends,
                                                             provider: blobProvider))
            }
        } withDependencies: {
            $0.tcpConnectionPool = TCPConnectionPool.liveValue
            edges.dependencies(&$0)
        }
    }

    // MARK: Lifecycle

    /// Register our sync destination (first time), dial every enabled relay, announce on connect,
    /// and hand Transport any pushed packets that arrived while stopped.
    public func start() {
        guard !isStarted else { return }
        isStarted = true
        store.send(.start)
        let pushed = pendingPushed
        pendingPushed = []
        if !pushed.isEmpty { injectPushed(pushed) }
    }

    /// Close every socket (the hub sees the close and may push to us) and fail every pull in flight.
    public func stop() {
        guard isStarted else { return }
        isStarted = false
        store.send(.stop)
        requests.failAll()
        blobReceiver.failAll()
        blobSends.releaseAll()
    }

    /// `stop()`. The event streams stay open: a later `start()` resumes them.
    public func shutdown() { stop() }

    // MARK: Events

    /// A new stream of everything the mesh tells the app. Any number of subscribers; each sees the
    /// events emitted after it subscribed (the first also gets those emitted while nobody listened).
    public nonisolated func events() -> AsyncStream<MeshEvent> { hub.subscribe() }

    // MARK: Status

    public var isOnline: Bool { store.state.isOnline }
    public func hasPath(to peer: IdentityHash) -> Bool { store.state.hasReachablePath(to: peer) }
    public func requestPath(to peer: IdentityHash) { store.send(.requestPath(to: peer)) }
    /// Set the display name our announces carry, and announce (rate-limited) when online.
    public func announce(_ displayName: String?) { store.send(.announce(displayName)) }
    /// Links open on our endpoint (both directions).
    var openLinkCount: Int { store.state.endpoint.links.count }

    // MARK: Sending

    /// One packet per recipient (never ourselves): the whole record when it fits, otherwise a nudge
    /// signed for that recipient's sync destination. A pathless recipient's packet is queued and its
    /// path requested (`MeshRoot`).
    public func deliver(_ record: RecordEnvelope, to recipients: [IdentityHash]) {
        for (peer, plaintext) in Self.packets(for: record, to: recipients, sender: identity) {
            store.send(.sendPacket(to: peer, plaintext: plaintext,
                                   receiptToken: Self.receiptToken(record: record.id, recipient: peer)))
        }
    }

    /// The receipt token of the packet carrying `record` to `recipient`: the record id then the
    /// recipient's identity hash, so a proof names the outbox row it settles without a lookup.
    nonisolated static func receiptToken(record: RecordID, recipient: IdentityHash) -> Data {
        record.bytes + recipient.bytes
    }

    /// The (record, recipient) a receipt token names; nil for a token not made by `receiptToken`.
    nonisolated static func decodeReceiptToken(_ token: Data) -> (record: RecordID, recipient: IdentityHash)? {
        guard token.count == RecordID.length + IdentityHash.length,
              let record = RecordID(Data(token.prefix(RecordID.length))),
              let recipient = IdentityHash(Data(token.suffix(IdentityHash.length)))
        else { return nil }
        return (record, recipient)
    }

    nonisolated static func packets(for record: RecordEnvelope, to recipients: [IdentityHash],
                                    sender: Identity) -> [(IdentityHash, Data)] {
        let inline = SyncPacket.inline(recordJSON: record.bytes)
        let nudge = SyncPacket.nudge(scopeWire: record.scope.wire, recordID: record.id.bytes,
                                     sender: sender.hash, kind: record.kind.rawValue)
        var seen = Set<IdentityHash>()
        return recipients.compactMap { peer in
            guard peer.bytes != sender.hash, seen.insert(peer).inserted else { return nil }
            let syncHash = MeshRoot.syncDestination(for: peer)
            guard let bytes = inline.encoded(signingWith: sender.sign, recipientSyncHash: syncHash)
                ?? nudge.encoded(signingWith: sender.sign, recipientSyncHash: syncHash)
            else { return nil }
            return (peer, bytes)
        }
    }

    // MARK: Pulls

    /// Pull from `peer` over an identified Link on `reticasocial/sync`. Throws `MeshLinkError` when
    /// the link or the response does not come within `timeout` (per phase) or fails,
    /// `MeshRuntimeError.stopped` when stopped, or a decoding error for a malformed reply. The link is
    /// closed whatever the outcome.
    public func pull(_ request: SyncRequest, from peer: IdentityHash,
                     timeout: Double = MeshRuntime.requestTimeout) async throws -> SyncReply {
        guard isStarted else { throw MeshRuntimeError.stopped }
        let body = try JSONEncoder().encode(request)
        let store = self.store
        let data = try await requests.request(path: SocialConfig.syncRequestPath, body: body, to: peer,
                                              timeout: timeout) { store.send($0) }
        return try JSONDecoder().decode(SyncReply.self, from: data)
    }

    /// One request over an identified Link to any destination hash (a push hub). `data` is sent as
    /// is (the hub's body is already a msgpack map) and the reply returned as is. With no usable
    /// path the open waits for one (the path is requested) within `timeout`.
    public func hubRequest(destination: Data, path: String, data: Data,
                           timeout: Double = MeshRuntime.requestTimeout) async throws -> Data {
        guard isStarted else { throw MeshRuntimeError.stopped }
        let store = self.store
        return try await requests.request(destination: destination, path: path, body: data, raw: true,
                                          timeout: timeout) { store.send($0) }
    }

    /// Install the responder for inbound pulls (replaces any earlier one). Until one is installed,
    /// every pull is answered with an empty reply.
    public nonisolated func serve(_ responder: @escaping Responder) {
        self.responder.setValue(responder)
    }

    // MARK: Blobs

    /// Fetch `blob`, which `record` refers to, from `peer` over an identified Link (`BlobWire`).
    /// The peer's offer and the bytes received are both refused above `maxBytes`, and the bytes are
    /// returned only when their SHA-256 is `blob`. `progress` reports bytes received and expected.
    /// Throws a `BlobFetchError`, `MeshLinkError` when the link, the reply or the Resource does not
    /// come (`timeout` per phase; then no Resource activity for `BlobWire.idleTimeout`), or
    /// `MeshRuntimeError.stopped`. The link is closed whatever the outcome.
    public func fetchBlob(_ blob: BlobID, record: RecordID, from peer: IdentityHash, maxBytes: Int,
                          timeout: Double = MeshRuntime.requestTimeout, identify: Bool = true,
                          progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }) async throws -> Data {
        guard isStarted else { throw MeshRuntimeError.stopped }
        let store = self.store
        return try await requests.fetchBlob(blob, record: record, from: peer, maxBytes: maxBytes,
                                            timeout: timeout, identify: identify, receiver: blobReceiver,
                                            progress: progress) { store.send($0) }
    }

    /// Install the provider inbound blob requests are answered from (replaces any earlier one).
    /// Until one is installed every request is refused.
    public nonisolated func serveBlobs(_ provider: @escaping BlobProvider) {
        blobProvider.setValue(provider)
    }

    // MARK: Push

    /// Raw packets the push hub delivered (the app-group inbox), handed to Transport as if received
    /// on the hub's socket (`receivedPushed`: decrypted with the whole ratchet ring). Ours surface on
    /// `events()` like live packets. While stopped they are kept (bounded) until `start()`, because
    /// a packet Transport sees before our destination is registered is dropped and never re-ingested.
    public func injectPushed(_ packets: [Data]) {
        guard isStarted, store.state.syncHash != nil else {
            pendingPushed = Array((pendingPushed + packets).suffix(Self.maxPendingPushed))
            return
        }
        let interface = store.state.endpoint.tcpClients.ids.first ?? Self.pushFallbackInterface
        for raw in packets {
            store.send(.endpoint(.transport(.receivedPushed(interface, raw))))
        }
    }

    // MARK: Delegate router

    /// Every `MeshRoot` delegate: link outcomes to the request driver, packets and reachability to
    /// `events()`, inbound pulls to the installed responder.
    nonisolated static func route(
        _ delegate: MeshRoot.Action.Delegate, state: MeshRoot.State,
        requests: MeshLinkRequests, hub: MeshEventHub, responder: LockIsolated<Responder?>,
        keyFor: @escaping @Sendable (IdentityHash) -> Data?,
        blobs: BlobPlumbing
    ) -> Effect<MeshRoot.Action> {
        var effects: [Effect<MeshRoot.Action>] = []
        if let follow = requests.handle(delegate) { effects.append(.send(follow)) }
        switch delegate {
        case let .packet(plaintext):
            if let event = event(forPacket: plaintext, state: state, keyFor: keyFor) { hub.emit(event) }
        case let .peerReachable(peer):
            hub.emit(.peerReachable(peer))
        case let .delivered(token):
            if let (record, recipient) = decodeReceiptToken(token) {
                hub.emit(.delivered(record: record, to: recipient))
            }
        case .online:
            hub.emit(.transportOnline)
        case let .requestReceived(linkID, requestID, path, body, requester):
            guard path == SocialConfig.syncRequestPath else { break }
            effects.append(.run { send in
                let reply = await serveReply(body, requester: requester, responder: responder.value)
                await send(.sendResponse(linkID: linkID, requestID: requestID, body: encodeSyncReply(reply)))
            })
        case let .linkClosed(linkID):
            // A fetch awaiting its Resource there fails now; a send there is over.
            blobs.receiver.linkClosed(linkID)
            blobs.sends.release(linkID)
        case let .blobResource(signal):
            switch signal {
            case let .concluded(linkID), let .failed(linkID): blobs.sends.release(linkID)
            case .received, .progress: break
            }
            blobs.receiver.handle(signal)
        case let .blobRequested(linkID, requestID, blob, record, requester):
            effects.append(answerBlobRequest(linkID: linkID, requestID: requestID, blob: blob, record: record,
                                             requester: requester, state: state, blobs: blobs))
        case .offline, .linkEstablished, .linkFailed, .responseReceived, .requestFailed:
            break
        }
        return .merge(effects)
    }

    /// Answer one blob request on our sync link `linkID`: refused with no provider, or when the
    /// provider refuses or has under `BlobWire.minimumSize` bytes; busy when the link is gone or
    /// already sending, when `maxBlobSends` sends are under way, or when the provider says so;
    /// otherwise the size, followed by the bytes as a Resource on the same link. The link is
    /// reserved BEFORE the provider runs, so two requests racing on it cannot both pass.
    nonisolated static func answerBlobRequest(
        linkID: Data, requestID: Data, blob: BlobID, record: RecordID, requester: IdentityHash?,
        state: MeshRoot.State, blobs: BlobPlumbing
    ) -> Effect<MeshRoot.Action> {
        guard let provider = blobs.provider.value else {
            return .send(.sendBlobReply(linkID: linkID, requestID: requestID, value: BlobWire.refused))
        }
        guard state.endpoint.links.contains(where: { $0.linkID == linkID }), blobs.sends.reserve(linkID) else {
            return .send(.sendBlobReply(linkID: linkID, requestID: requestID, value: BlobWire.busy))
        }
        let sends = blobs.sends
        return .run { send in
            let answer = await provider(blob, record, requester)
            guard case let .bytes(bytes) = answer, bytes.count >= BlobWire.minimumSize else {
                sends.release(linkID)
                await send(.sendBlobReply(linkID: linkID, requestID: requestID,
                                          value: answer == .busy ? BlobWire.busy : BlobWire.refused))
                return
            }
            // The link closed while the provider ran: its reservation went with it, and there is
            // nothing to send on.
            guard sends.isReserved(linkID) else { return }
            await send(.sendBlobReply(linkID: linkID, requestID: requestID, value: UInt64(bytes.count)))
            await send(.sendResource(linkID: linkID, data: bytes))
        }
    }

    /// A packet on our sync destination as an event: an inline record that verifies, or a nudge
    /// signed for OUR sync hash by a sender whose key `keyFor` (else its announce) gives. nil for
    /// anything else.
    nonisolated static func event(forPacket plaintext: Data, state: MeshRoot.State,
                                  keyFor: (IdentityHash) -> Data?) -> MeshEvent? {
        guard let mine = state.syncHash else { return nil }
        let packet = SyncPacket.decode(plaintext, mySyncHash: mine) { sender in
            if let id = IdentityHash(sender), let key = keyFor(id) { return key }
            return state.endpoint.recall(identityHash: sender)?.publicKey
        }
        switch packet {
        case let .inline(recordJSON)?:
            // An inline packet names no sender: the record's author is in the JSON.
            return .recordReceived(recordJSON, from: nil)
        case let .nudge(scopeWire, recordID, sender, kind)?:
            guard let scope = SocialKernel.Scope(wire: scopeWire), let id = RecordID(recordID),
                  let kind = RecordKind(rawValue: kind), let from = IdentityHash(sender)
            else { return nil }
            return .nudged(scope: scope, record: id, kind: kind, from: from)
        case nil:
            return nil
        }
    }

    /// The (capped) answer to one inbound pull. Empty without a responder or for a malformed request.
    nonisolated static func serveReply(_ body: Data, requester: IdentityHash?, responder: Responder?) async -> SyncReply {
        guard let responder, let request = try? JSONDecoder().decode(SyncRequest.self, from: body) else { return .empty }
        return capSyncReply(await responder(request, requester))
    }
}

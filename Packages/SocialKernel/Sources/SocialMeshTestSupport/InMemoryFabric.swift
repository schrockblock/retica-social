import Foundation
import CryptoKit
import ComposableArchitecture
import SocialKernel
import SocialNotify

/// A deterministic in-process network of `MeshClient`s for multi-phone tests. Adapted from Nbhd's
/// `InMemoryFabric`.
///
/// What it does: `deliver` decides inline against nudge with the real `SyncPacket` size check and
/// yields `.recordReceived` or `.nudged` on each recipient's `incoming()`; deliveries to (or from) an
/// offline node queue and flush when it comes online, after which every other online node gets
/// `.peerReachable` for it and it gets `.transportOnline`; `pull` calls the target's `serve`
/// responder with the caller's identity as `requester`, and throws when either end is offline.
///
/// Delivery proofs (`proofs`, on by default): every packet put on an online recipient's stream
/// yields `.delivered(record:to:)` on the sender's, when the sender is online then. A packet held
/// for an offline recipient and handed over when it comes back (the `heldForRecipient` mode, which
/// stands for the push hub holding it) yields no proof, as ReTiCA gives none in time for a pushed
/// packet.
///
/// `offlinePackets = .lostUnlessResent` models the live client instead of a hub: a packet to (or
/// from) a node that is offline waits in the SENDER's memory, at most
/// `MeshClient.pathlessQueueDepth` per recipient (newest kept, one per record), and goes when both
/// ends are online; the sender re-registering (a relaunch) loses it. `dropNextPackets(to:)` loses
/// packets in flight (no event, no proof).
///
/// Re-registering an identity (an app relaunch) that is offline keeps it offline, and keeps what the
/// hub held for it (`heldForRecipient`); a relaunch while online starts from an empty inbox, as
/// before. `sent(of:from:)` counts every packet a sender transmitted for a record, those the hub
/// held for a sleeper included; `refusePulls(to:when:)` makes a server drop off for chosen pulls.
///
/// Blobs: `fetchBlob` calls the target's `serveBlobs` provider with the caller's identity and ends
/// as the live client does (`.notHeld`, `.busy`, `.tooLarge`, `.hashMismatch`, or the bytes); it
/// throws `Unreachable` when either end is offline. Transfers and bytes are counted per (server,
/// requester); `corruptBlobs(from:)` and `oversizeBlobs(from:)` make a server send wrong or too many
/// bytes.
///
/// What it does not model: real packet encryption and wire sizes beyond the inline check, path
/// discovery (an online, registered node always has a path), Link timing, the hub, APNs, a proof
/// lost on its way back while the packet arrived, the time a blob takes on the wire, a transfer
/// failing part-way, an unidentified blob requester (the caller is always identified), the live
/// client's own limit on sends at once (`MeshRuntime(maxBlobSends:)`).
public final class InMemoryFabric: @unchecked Sendable {
    public struct Unreachable: Error, Equatable, Sendable {
        public let peer: IdentityHash
    }

    /// What happens to a packet whose recipient (or sender) is offline.
    public enum OfflinePackets: Sendable {
        /// Held for the recipient and handed over when it comes online, with no proof (a push
        /// hub's behaviour; the default, as the fabric always did).
        case heldForRecipient
        /// Held in the sender's memory only, as the live client's path wait: lost if the sender
        /// relaunches first.
        case lostUnlessResent
    }

    private struct PairKey: Hashable {
        var record: RecordID
        var recipient: IdentityHash
    }

    private struct BlobPair: Hashable {
        var server: IdentityHash
        var requester: IdentityHash
    }

    /// One blob request that reached an online server.
    public struct BlobAsk: Equatable, Sendable {
        public var blob: BlobID
        public var record: RecordID
        public var server: IdentityHash
        public var requester: IdentityHash
    }

    private struct Node {
        var continuation: AsyncStream<MeshEvent>.Continuation
        var stream: AsyncStream<MeshEvent>
        var online = true
        var responder: (@Sendable (SyncRequest, IdentityHash?) async -> SyncReply)?
        var blobProvider: (@Sendable (BlobID, RecordID, IdentityHash?) async -> BlobAnswer)?
        /// Events for this node held while it is offline.
        var inbox: [MeshEvent] = []
        /// Deliveries this node made while offline, sent when it comes online.
        var outbox: [(RecordEnvelope, [IdentityHash])] = []
        var delivered = 0
        var pulls = 0
    }

    private let lock = NSLock()
    private var nodes: [IdentityHash: Node] = [:]
    /// Deliveries addressed to identities not registered yet.
    private var unregistered: [IdentityHash: [MeshEvent]] = [:]
    private let inlineLimit: Int
    private var offlineMode: OfflinePackets = .heldForRecipient
    private var proofsOn = true
    /// `lostUnlessResent`: packets waiting in each sender's memory, per recipient, oldest first.
    private var pathWait: [IdentityHash: [IdentityHash: [RecordEnvelope]]] = [:]
    /// Packets still to be lost in flight, per recipient.
    private var toDrop: [IdentityHash: Int] = [:]
    /// Packets put on the air (handed over or lost in flight), per (record, recipient).
    private var aired: [PairKey: Int] = [:]
    /// The same, per (record, sender).
    private var airedBy: [PairKey: Int] = [:]
    /// Packets each sender transmitted per record: put on the air, or handed to the hub for an
    /// offline recipient (`heldForRecipient`), per (record, sender).
    private var sentBy: [PairKey: Int] = [:]
    /// Pulls a node is refusing to answer: `refusePulls(to:when:)`.
    private var pullRefusals: [IdentityHash: @Sendable (SyncRequest) -> Bool] = [:]
    private var proofsSent = 0
    /// Blob transfers and their bytes, per (server, requester).
    private var blobTransferCount: [BlobPair: Int] = [:]
    private var blobByteCount: [BlobPair: Int] = [:]
    private var blobAsks: [BlobAsk] = []
    /// Providers answering right now, and the most at once, per server.
    private var blobServing: [IdentityHash: Int] = [:]
    private var blobServingPeak: [IdentityHash: Int] = [:]
    private var corruptServers: Set<IdentityHash> = []
    private var oversizeServers: Set<IdentityHash> = []

    public init(inlineLimit: Int = SyncPacket.maxPlaintext) {
        self.inlineLimit = inlineLimit
    }

    /// What happens to packets for (or from) an offline node; see `OfflinePackets`.
    public var offlinePackets: OfflinePackets {
        get { locked { offlineMode } }
        set { locked { offlineMode = newValue } }
    }

    /// Whether senders get `.delivered` for packets handed over live.
    public var proofs: Bool {
        get { locked { proofsOn } }
        set { locked { proofsOn = newValue } }
    }

    /// The next `count` packets addressed to `recipient` are lost in flight: no event, no proof.
    public func dropNextPackets(to recipient: IdentityHash, count: Int = 1) {
        locked { toDrop[recipient, default: 0] += count }
    }

    /// Packets carrying `record` put on the air to `recipient` (handed over or lost in flight).
    /// A packet waiting for a path is not on the air yet.
    public func packets(of record: RecordID, to recipient: IdentityHash) -> Int {
        locked { aired[PairKey(record: record, recipient: recipient)] ?? 0 }
    }

    /// Packets carrying `record` that `sender` put on the air (handed over or lost in flight):
    /// a phone's own cost for one record, publishing or forwarding.
    public func packets(of record: RecordID, from sender: IdentityHash) -> Int {
        locked { airedBy[PairKey(record: record, recipient: sender)] ?? 0 }
    }

    /// Packets carrying `record` that `sender` transmitted, whether handed over at once, lost in
    /// flight, or held by the hub for an offline recipient (`heldForRecipient`, counted when sent, not
    /// when handed over). A packet still waiting in the sender's own memory (`lostUnlessResent`) is
    /// counted when it goes. A phone's whole cost for one record, including to recipients asleep.
    public func sent(of record: RecordID, from sender: IdentityHash) -> Int {
        locked { sentBy[PairKey(record: record, recipient: sender)] ?? 0 }
    }

    /// From now on, pulls sent to `server` for which `refuse` returns true fail as if `server` were
    /// unreachable (the requester sees a thrown error); nil answers every pull again. A fault
    /// injector: a server that drops off partway through a series of pulls.
    public func refusePulls(to server: IdentityHash, when refuse: (@Sendable (SyncRequest) -> Bool)?) {
        locked { pullRefusals[server] = refuse }
    }

    /// Packets for `recipient` waiting in `sender`'s memory (`lostUnlessResent`).
    public func waiting(from sender: IdentityHash, to recipient: IdentityHash) -> Int {
        locked { pathWait[sender]?[recipient]?.count ?? 0 }
    }

    /// Proofs yielded to senders so far.
    public var proofCount: Int { locked { proofsSent } }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// Register a node (online) and return a `MeshClient` bound to it.
    public func register(_ id: IdentityHash) -> MeshClient {
        let (stream, continuation) = AsyncStream<MeshEvent>.makeStream()
        locked {
            var node = Node(continuation: continuation, stream: stream)
            if let old = nodes[id], !old.online {
                // A relaunch while off the air: still off the air, and the hub still holds what it
                // held for this identity (handed over when it comes online).
                node.online = false
                node.inbox = old.inbox
            }
            for event in unregistered.removeValue(forKey: id) ?? [] {
                continuation.yield(event)
                node.delivered += 1
            }
            nodes[id] = node
            // A new registration is a new process: what the old one held in memory is gone.
            pathWait[id] = nil
        }
        return MeshClient(
            deliver: { [weak self] record, recipients in
                self?.deliver(record, from: id, to: recipients)
            },
            pull: { [weak self] request, peer in
                guard let self else { throw Unreachable(peer: peer) }
                let reachable: (Bool, (@Sendable (SyncRequest, IdentityHash?) async -> SyncReply)?) = self.locked {
                    guard self.nodes[id]?.online == true, self.nodes[peer]?.online == true else { return (false, nil) }
                    if let refuse = self.pullRefusals[peer], refuse(request) { return (false, nil) }
                    self.nodes[id]?.pulls += 1
                    return (true, self.nodes[peer]?.responder)
                }
                guard reachable.0 else { throw Unreachable(peer: peer) }
                guard let responder = reachable.1 else { return .empty }
                // As the live runtime: the request travels as JSON, the reply is capped
                // (`MeshRuntime.serveReply`) and travels as `encodeSyncReply` JSON.
                let wire = try JSONDecoder().decode(SyncRequest.self, from: JSONEncoder().encode(request))
                let reply = capSyncReply(await responder(wire, id))
                return try JSONDecoder().decode(SyncReply.self, from: encodeSyncReply(reply))
            },
            serve: { [weak self] responder in
                self?.locked { self?.nodes[id]?.responder = responder }
            },
            incoming: { stream },
            isOnline: { [weak self] in self?.locked { self?.nodes[id]?.online } ?? false },
            hasPath: { [weak self] peer in
                self?.locked {
                    guard let self else { return false }
                    // Live, an offline sender has no usable path to anyone.
                    if self.offlineMode == .lostUnlessResent, self.nodes[id]?.online != true { return false }
                    return self.nodes[peer]?.online ?? false
                } ?? false
            },
            requestPath: { _ in },
            announce: { _ in },
            injectPushed: { _ in },
            hubRequest: { _, _, _ in throw Unreachable(peer: id) },
            shutdown: {},
            fetchBlob: { [weak self] blob, record, peer, maxBytes, progress in
                guard let self else { throw Unreachable(peer: peer) }
                return try await self.fetchBlob(blob, record: record, by: id, from: peer, maxBytes: maxBytes,
                                                progress: progress)
            },
            serveBlobs: { [weak self] provider in
                self?.locked { self?.nodes[id]?.blobProvider = provider }
            }
        )
    }

    // MARK: - Blobs

    /// One blob fetch by `requester` from `server`, with the live client's outcomes: throws
    /// `Unreachable` when either end is offline, `.notHeld` for a refusal (or no provider), `.busy`,
    /// `.tooLarge` for an offer above `maxBytes` (nothing is then transferred), `.hashMismatch` for
    /// bytes that are not `blob` (they were transferred, and are counted).
    private func fetchBlob(_ blob: BlobID, record: RecordID, by requester: IdentityHash, from server: IdentityHash,
                           maxBytes: Int, progress: @Sendable (Int, Int) -> Void) async throws -> Data {
        let pair = BlobPair(server: server, requester: requester)
        typealias Provider = @Sendable (BlobID, RecordID, IdentityHash?) async -> BlobAnswer
        let reached: (Bool, Provider?) = locked {
            guard nodes[requester]?.online == true, nodes[server]?.online == true else { return (false, nil) }
            blobAsks.append(BlobAsk(blob: blob, record: record, server: server, requester: requester))
            let serving = (blobServing[server] ?? 0) + 1
            blobServing[server] = serving
            blobServingPeak[server] = max(blobServingPeak[server] ?? 0, serving)
            return (true, nodes[server]?.blobProvider)
        }
        guard reached.0 else { throw Unreachable(peer: server) }
        defer { locked { blobServing[server] = max(0, (blobServing[server] ?? 1) - 1) } }
        guard let provider = reached.1 else { throw BlobFetchError.notHeld }
        switch await provider(blob, record, requester) {
        case .refused:
            throw BlobFetchError.notHeld
        case .busy:
            throw BlobFetchError.busy
        case var .bytes(bytes):
            let (corrupt, oversize) = locked { (corruptServers.contains(server), oversizeServers.contains(server)) }
            if corrupt, !bytes.isEmpty { bytes[bytes.startIndex] ^= 0xFF }
            if oversize { bytes.append(contentsOf: Data(count: max(1, maxBytes - bytes.count + 1))) }
            // The offer names the size: above the ceiling the requester stops before any transfer.
            guard bytes.count <= maxBytes else { throw BlobFetchError.tooLarge }
            // The requester went away, or the server did, while the provider ran.
            let stillUp = locked { nodes[requester]?.online == true && nodes[server]?.online == true }
            guard stillUp else { throw Unreachable(peer: server) }
            locked {
                blobTransferCount[pair, default: 0] += 1
                blobByteCount[pair, default: 0] += bytes.count
            }
            progress(bytes.count, bytes.count)
            guard Data(SHA256.hash(data: bytes)) == blob else { throw BlobFetchError.hashMismatch }
            return bytes
        }
    }

    /// From now on (`on`), every blob `server` sends has a flipped first byte: what a holder
    /// substituting another picture looks like to the requester.
    public func corruptBlobs(from server: IdentityHash, _ on: Bool = true) {
        locked { if on { corruptServers.insert(server) } else { corruptServers.remove(server) } }
    }

    /// From now on (`on`), every blob `server` offers is longer than the requester's ceiling.
    public func oversizeBlobs(from server: IdentityHash, _ on: Bool = true) {
        locked { if on { oversizeServers.insert(server) } else { oversizeServers.remove(server) } }
    }

    /// Blob transfers `server` made (bytes actually sent, wrong ones included), to `requester` or,
    /// when nil, to anyone.
    public func blobTransfers(from server: IdentityHash, to requester: IdentityHash? = nil) -> Int {
        locked {
            blobTransferCount.filter { $0.key.server == server && (requester == nil || $0.key.requester == requester) }
                .reduce(0) { $0 + $1.value }
        }
    }

    /// Blob bytes `requester` received (wrong ones included), from `server` or, when nil, from anyone.
    public func blobBytes(to requester: IdentityHash, from server: IdentityHash? = nil) -> Int {
        locked {
            blobByteCount.filter { $0.key.requester == requester && (server == nil || $0.key.server == server) }
                .reduce(0) { $0 + $1.value }
        }
    }

    /// Every blob request that reached an online server, in order, whatever its answer.
    public var blobRequests: [BlobAsk] { locked { blobAsks } }

    /// The servers `requester` asked for `blob`, in the order it asked them.
    public func blobServersAsked(by requester: IdentityHash, for blob: BlobID) -> [IdentityHash] {
        locked { blobAsks.filter { $0.requester == requester && $0.blob == blob }.map(\.server) }
    }

    /// The most blob requests `server`'s provider was answering at one moment. The fabric moves the
    /// bytes in no time, so this counts providers running at once, not transfers on the wire.
    public func peakBlobServing(_ server: IdentityHash) -> Int {
        locked { blobServingPeak[server] ?? 0 }
    }

    /// Take a node off the air or bring it back. Offline: deliveries to and from it queue, pulls to
    /// and from it throw. Online again: its outbox goes out, its inbox flushes, it gets
    /// `.transportOnline`, and every other online node gets `.peerReachable(id)`.
    public func setOnline(_ id: IdentityHash, _ online: Bool) {
        let outbox: [(RecordEnvelope, [IdentityHash])] = locked {
            guard var node = nodes[id], node.online != online else { return [] }
            node.online = online
            var outbox: [(RecordEnvelope, [IdentityHash])] = []
            if online {
                for event in node.inbox {
                    node.continuation.yield(event)
                    node.delivered += 1
                }
                node.inbox = []
                outbox = node.outbox
                node.outbox = []
            }
            nodes[id] = node
            if online {
                // The path wait: what this node held for online peers, and what online peers held
                // for it, goes now (before anyone hears it is reachable, as a path comes first).
                for (recipient, records) in (pathWait[id] ?? [:]).sorted(by: { $0.key < $1.key })
                    where nodes[recipient]?.online == true {
                    pathWait[id]?[recipient] = nil
                    for record in records { air(record, from: id, to: recipient) }
                }
                for sender in pathWait.keys.sorted() where sender != id && nodes[sender]?.online == true {
                    guard let records = pathWait[sender]?[id] else { continue }
                    pathWait[sender]?[id] = nil
                    for record in records { air(record, from: sender, to: id) }
                }
            }
            for (peer, other) in nodes where peer != id && other.online {
                other.continuation.yield(online ? .peerReachable(id) : .peerLost(id))
            }
            if online {
                node.continuation.yield(.transportOnline)
                for (peer, other) in nodes where peer != id && other.online {
                    node.continuation.yield(.peerReachable(peer))
                }
            }
            return outbox
        }
        for (record, recipients) in outbox {
            deliver(record, from: id, to: recipients)
        }
    }

    /// Packets (inline records and nudges) put on `id`'s incoming stream so far.
    public func deliveries(to id: IdentityHash) -> Int {
        locked { nodes[id]?.delivered ?? 0 }
    }

    /// Pulls `id` has made that reached an online peer.
    public func pulls(by id: IdentityHash) -> Int {
        locked { nodes[id]?.pulls ?? 0 }
    }

    /// True when `record` fits one packet (the live client's inline/nudge decision).
    public func travelsInline(_ record: RecordEnvelope) -> Bool {
        guard let packet = SyncPacket.inline(recordJSON: record.bytes)
            .encoded(signingWith: { _ in Data(count: 64) }, recipientSyncHash: Data(count: 16))
        else { return false }
        return packet.count <= inlineLimit
    }

    private func event(for record: RecordEnvelope, from sender: IdentityHash) -> MeshEvent {
        travelsInline(record)
            ? .recordReceived(record.bytes, from: sender)
            : .nudged(scope: record.scope, record: record.id, kind: record.kind, from: sender)
    }

    private func deliver(_ record: RecordEnvelope, from sender: IdentityHash, to recipients: [IdentityHash]) {
        let event = event(for: record, from: sender)
        locked {
            let senderOnline = nodes[sender]?.online != false
            if offlineMode == .heldForRecipient, !senderOnline {
                nodes[sender]?.outbox.append((record, recipients))
                return
            }
            for recipient in recipients where recipient != sender {
                guard let node = nodes[recipient] else {
                    unregistered[recipient, default: []].append(event)
                    sentBy[PairKey(record: record.id, recipient: sender), default: 0] += 1
                    continue
                }
                if node.online, senderOnline {
                    air(record, from: sender, to: recipient)
                } else if offlineMode == .lostUnlessResent {
                    var queue = pathWait[sender]?[recipient] ?? []
                    queue.removeAll { $0.id == record.id }
                    queue.append(record)
                    pathWait[sender, default: [:]][recipient] = Array(queue.suffix(MeshClient.pathlessQueueDepth))
                } else {
                    nodes[recipient]?.inbox.append(event)
                    sentBy[PairKey(record: record.id, recipient: sender), default: 0] += 1
                }
            }
        }
    }

    /// One packet on the air from `sender` to the online `recipient` (call with the lock held):
    /// lost in flight if a drop is pending, otherwise handed over and, when proofs are on and the
    /// sender is online, proved.
    private func air(_ record: RecordEnvelope, from sender: IdentityHash, to recipient: IdentityHash) {
        aired[PairKey(record: record.id, recipient: recipient), default: 0] += 1
        airedBy[PairKey(record: record.id, recipient: sender), default: 0] += 1
        sentBy[PairKey(record: record.id, recipient: sender), default: 0] += 1
        if let pending = toDrop[recipient], pending > 0 {
            toDrop[recipient] = pending - 1
            return
        }
        guard var node = nodes[recipient] else { return }
        node.continuation.yield(event(for: record, from: sender))
        node.delivered += 1
        nodes[recipient] = node
        if proofsOn, let origin = nodes[sender], origin.online {
            origin.continuation.yield(.delivered(record: record.id, to: recipient))
            proofsSent += 1
        }
    }
}

/// Await `condition`, polling. For in-process fabric tests.
public func poll(timeout: Duration = .seconds(2), _ condition: @Sendable () async -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if await condition() { return true }
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

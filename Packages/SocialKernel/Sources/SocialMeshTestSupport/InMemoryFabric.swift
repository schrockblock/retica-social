import Foundation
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
/// What it does not model: real packet encryption and wire sizes beyond the inline check, path
/// discovery (an online, registered node always has a path), Link timing, the hub, APNs.
public final class InMemoryFabric: @unchecked Sendable {
    public struct Unreachable: Error, Equatable, Sendable {
        public let peer: IdentityHash
    }

    private struct Node {
        var continuation: AsyncStream<MeshEvent>.Continuation
        var stream: AsyncStream<MeshEvent>
        var online = true
        var responder: (@Sendable (SyncRequest, IdentityHash?) async -> SyncReply)?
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

    public init(inlineLimit: Int = SyncPacket.maxPlaintext) {
        self.inlineLimit = inlineLimit
    }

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
            for event in unregistered.removeValue(forKey: id) ?? [] {
                continuation.yield(event)
                node.delivered += 1
            }
            nodes[id] = node
        }
        return MeshClient(
            deliver: { [weak self] record, recipients in
                self?.deliver(record, from: id, to: recipients)
            },
            pull: { [weak self] request, peer in
                guard let self else { throw Unreachable(peer: peer) }
                let reachable: (Bool, (@Sendable (SyncRequest, IdentityHash?) async -> SyncReply)?) = self.locked {
                    guard self.nodes[id]?.online == true, self.nodes[peer]?.online == true else { return (false, nil) }
                    self.nodes[id]?.pulls += 1
                    return (true, self.nodes[peer]?.responder)
                }
                guard reachable.0 else { throw Unreachable(peer: peer) }
                guard let responder = reachable.1 else { return .empty }
                return await responder(request, id)
            },
            serve: { [weak self] responder in
                self?.locked { self?.nodes[id]?.responder = responder }
            },
            incoming: { stream },
            isOnline: { [weak self] in self?.locked { self?.nodes[id]?.online } ?? false },
            hasPath: { [weak self] peer in self?.locked { self?.nodes[peer]?.online } ?? false },
            requestPath: { _ in },
            announce: { _ in },
            injectPushed: { _ in },
            hubRequest: { _, _, _ in throw Unreachable(peer: id) },
            shutdown: {}
        )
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

    private func deliver(_ record: RecordEnvelope, from sender: IdentityHash, to recipients: [IdentityHash]) {
        let event: MeshEvent = travelsInline(record)
            ? .recordReceived(record.bytes, from: sender)
            : .nudged(scope: record.scope, record: record.id, kind: record.kind, from: sender)
        locked {
            guard nodes[sender]?.online != false else {
                nodes[sender]?.outbox.append((record, recipients))
                return
            }
            for recipient in recipients where recipient != sender {
                guard var node = nodes[recipient] else {
                    unregistered[recipient, default: []].append(event)
                    continue
                }
                if node.online {
                    node.continuation.yield(event)
                    node.delivered += 1
                } else {
                    node.inbox.append(event)
                }
                nodes[recipient] = node
            }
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

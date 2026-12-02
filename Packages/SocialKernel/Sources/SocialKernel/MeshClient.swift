import Foundation
import ComposableArchitecture

/// A pull: "send me the records in `scope` that I lack". `have` lists the ids I already hold in it
/// issued at or after `since` (milliseconds since 1970), so the set stays small; the responder may
/// skip records issued before `since` too.
public struct SyncRequest: Codable, Equatable, Sendable {
    public var scope: Scope
    public var have: [RecordID]
    public var since: UInt64

    public init(scope: Scope, have: [RecordID], since: UInt64) {
        self.scope = scope
        self.have = have
        self.since = since
    }
}

/// The answer to a pull: record JSON, each a `SignedRecord<Body>` encoding. Not a signed message:
/// every record is verified and authorized by the receiver on its own. An empty reply is also the
/// refusal (an unauthorized or unidentified requester), so refusal reveals nothing.
public struct SyncReply: Codable, Equatable, Sendable {
    public var records: [Data]

    public init(records: [Data]) {
        self.records = records
    }

    public static let empty = SyncReply(records: [])
}

/// What the mesh tells the app.
public enum MeshEvent: Equatable, Sendable {
    /// A whole record arrived inline (its JSON). `from` is the sending peer when known. Not yet
    /// verified or authorized: the receiver does both.
    case recordReceived(Data, from: IdentityHash?)
    /// A peer asks us to pull `record` in `scope` from it (the record did not fit one packet).
    case nudged(scope: Scope, record: RecordID, kind: RecordKind, from: IdentityHash)
    case peerReachable(IdentityHash)
    case peerLost(IdentityHash)
    /// The transport came (back) online: anything sent meanwhile may have been missed; catch up.
    case transportOnline
    /// The recipient's device proved it received the packet carrying `record` (a ReTiCA
    /// single-packet proof). Only for packets sent live: a packet the push hub held and delivered
    /// later is proved too late for the sender to be waiting, so it never produces this.
    case delivered(record: RecordID, to: IdentityHash)
}

extension MeshClient {
    /// Packets the live client keeps per pathless recipient while it waits for a path (newest
    /// kept). The durable outbox above it assumes no more than this many survive the wait.
    public static let pathlessQueueDepth = 4
}

/// The only thing features know about the network. The live client (SocialMesh) bridges ReTiCA;
/// tests use `InMemoryFabric` (SocialMeshTestSupport). This facade moves bytes and does NOT
/// authorize: the caller decides what it serves (`serve`) and what it accepts.
@DependencyClient
public struct MeshClient: Sendable {
    /// Send `record` to each of `to`: one packet per recipient, holding the whole record when it
    /// fits (`SyncPacket.inline`), otherwise a nudge. Recipients with no known path are queued (in
    /// memory, at most `pathlessQueueDepth` each) and receive it once a path appears. Each packet
    /// asks for a delivery proof, which comes back as `MeshEvent.delivered`.
    public var deliver: @Sendable (_ record: RecordEnvelope, _ to: [IdentityHash]) async -> Void
    /// Pull from one peer over an identified Link. Throws when the peer cannot be reached.
    public var pull: @Sendable (_ request: SyncRequest, _ from: IdentityHash) async throws -> SyncReply
    /// Register the responder for inbound pulls. `requester` is the identified caller, nil when the
    /// Link did not identify. Re-registering replaces it.
    public var serve: @Sendable (_ responder: @escaping @Sendable (SyncRequest, _ requester: IdentityHash?) async -> SyncReply) async -> Void
    public var incoming: @Sendable () -> AsyncStream<MeshEvent> = { .finished }
    public var isOnline: @Sendable () async -> Bool = { false }
    public var hasPath: @Sendable (IdentityHash) async -> Bool = { _ in false }
    public var requestPath: @Sendable (IdentityHash) async -> Void
    public var announce: @Sendable (_ displayName: String?) async -> Void
    /// Raw packets delivered by push (the app-group inbox), handled as if they arrived live.
    public var injectPushed: @Sendable ([Data]) async -> Void
    /// One request to a push hub over an identified Link to `destination`.
    public var hubRequest: @Sendable (_ destination: Data, _ path: String, _ data: Data) async throws -> Data
    public var shutdown: @Sendable () async -> Void
}

extension MeshClient: DependencyKey {
    /// Unimplemented: the app installs the live client (SocialMesh) when it builds the store.
    public static let liveValue = MeshClient()
    public static let testValue = MeshClient()
}

extension DependencyValues {
    public var meshClient: MeshClient {
        get { self[MeshClient.self] }
        set { self[MeshClient.self] = newValue }
    }
}

import Foundation
import ComposableArchitecture

/// A pull: "send me the records in `scope` that I lack". `have` lists the ids I already hold in it
/// issued at or after `since` (milliseconds since 1970), so the set stays small; the responder may
/// skip records issued before `since` too.
///
/// Every field after `since` is optional, absent from the JSON when nil, and decodes when absent,
/// so an older peer's request still decodes here and a new request with them nil encodes exactly
/// as before. At most one of the special forms is used per request:
/// - `membersOf`: answer with each named person's newest `join`, `leave` and `ban` in the scope,
///   whatever their age (a record from an author whose `join` I lack is held while I ask);
/// - `digest` and `governance` (with `have` empty): the scope is too big to list; the responder
///   answers `SyncReply.differing` for days whose ids differ, and every `roster` and `ban` when
///   `governance` differs;
/// - `want`: exactly these records, those the requester may read;
/// - `membersPage` with `membersAfter`: a page of current participants' `join` records in
///   ascending author order after the cursor (nil: from the start).
public struct SyncRequest: Codable, Equatable, Sendable {
    public var scope: Scope
    public var have: [RecordID]
    public var since: UInt64
    public var membersOf: [IdentityHash]?
    public var digest: [DayDigest]?
    public var governance: Data?
    public var want: [RecordID]?
    public var membersAfter: IdentityHash?
    public var membersPage: Bool?
    /// `true`: also send the `thumb` blobs you hold for the posts you return (`SyncReply.blobs`).
    /// Goes with any form; a responder that does not know it ignores it.
    public var thumbs: Bool?

    public init(scope: Scope, have: [RecordID], since: UInt64, membersOf: [IdentityHash]? = nil,
                digest: [DayDigest]? = nil, governance: Data? = nil, want: [RecordID]? = nil,
                membersAfter: IdentityHash? = nil, membersPage: Bool? = nil, thumbs: Bool? = nil) {
        self.thumbs = thumbs
        self.scope = scope
        self.have = have
        self.since = since
        self.membersOf = membersOf
        self.digest = digest
        self.governance = governance
        self.want = want
        self.membersAfter = membersAfter
        self.membersPage = membersPage
    }
}

/// The answer to a pull: record JSON, each a `SignedRecord<Body>` encoding. Not a signed message:
/// every record is verified and authorized by the receiver on its own. An empty reply is also the
/// refusal (an unauthorized or unidentified requester), so refusal reveals nothing.
///
/// The optional fields decode when absent and are left out of the JSON when nil:
/// - `differing`: for a digest request, each day whose ids differ, with the responder's ids;
/// - `nextMember`: for a member page, the cursor of the next page when more remain;
/// - `blobs`: for a request with `thumbs`, the bytes of `thumb` blobs the responder holds for the
///   posts in `records`. Each is named by its own SHA-256; the receiver matches it to a tier in a
///   signed post and drops any it cannot match.
public struct SyncReply: Codable, Equatable, Sendable {
    public var records: [Data]
    public var differing: [DayIDs]?
    public var nextMember: IdentityHash?
    public var blobs: [Data]?

    public init(records: [Data], differing: [DayIDs]? = nil, nextMember: IdentityHash? = nil,
                blobs: [Data]? = nil) {
        self.records = records
        self.differing = differing
        self.nextMember = nextMember
        self.blobs = blobs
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
    /// Fetch `blob`, which `record` refers to, from one peer over an identified Link. The peer's
    /// offer and the bytes received are both refused above `maxBytes` (the tier's signed size), and
    /// the bytes are returned only when their SHA-256 is `blob`. `progress` reports bytes received
    /// and bytes expected. Throws a `BlobFetchError`, or the transport's error when the peer cannot
    /// be reached.
    public var fetchBlob: @Sendable (_ blob: BlobID, _ record: RecordID, _ from: IdentityHash, _ maxBytes: Int,
                                     _ progress: @escaping @Sendable (Int, Int) -> Void) async throws -> Data
        = { _, _, _, _, _ in throw BlobFetchError.notHeld }
    /// Register the provider for inbound blob requests. `requester` is the identified caller, nil
    /// when the Link did not identify. Re-registering replaces it. The provider decides what is
    /// served; this facade does not authorize.
    public var serveBlobs: @Sendable (_ provider: @escaping @Sendable (_ blob: BlobID, _ record: RecordID,
                                      _ requester: IdentityHash?) async -> BlobAnswer) async -> Void
        = { _ in }
}

/// A provider's answer to one blob request. `refused` covers every reason not to serve (not held,
/// not allowed, retracted), so a refusal reveals nothing.
public enum BlobAnswer: Equatable, Sendable {
    case bytes(Data)
    case busy
    case refused
}

/// Why a blob fetch gave nothing. `notHeld` is the peer's refusal, whatever its reason.
public enum BlobFetchError: Error, Equatable, Sendable {
    case notHeld
    case busy
    case hashMismatch
    case tooLarge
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

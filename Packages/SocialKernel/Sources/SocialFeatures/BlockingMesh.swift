import Foundation
import ComposableArchitecture
import SocialKernel

/// The people I blocked, readable synchronously from any thread: the mesh decorator's view of the
/// block list. `AppFeature` fills it from the `BlockStore` at launch (before sync starts) and keeps
/// it in step on every block and unblock. The app installs ONE instance as the `blockedPeople`
/// dependency and wraps its mesh client with the same instance (`MeshClient.blocking(_:)`).
public final class BlockedPeople: Sendable {
    private let people: LockIsolated<Set<IdentityHash>>

    public init(_ people: Set<IdentityHash> = []) {
        self.people = LockIsolated(people)
    }

    public var current: Set<IdentityHash> { people.value }

    public func contains(_ person: IdentityHash) -> Bool {
        people.withValue { $0.contains(person) }
    }

    public func set(_ new: Set<IdentityHash>) {
        people.setValue(new)
    }
}

extension BlockedPeople: DependencyKey {
    /// One set for the app's lifetime; `AppRuntime` installs its own and wraps the mesh with it.
    public static let liveValue = BlockedPeople()
    public static var testValue: BlockedPeople { BlockedPeople() }
}

extension DependencyValues {
    public var blockedPeople: BlockedPeople {
        get { self[BlockedPeople.self] }
        set { self[BlockedPeople.self] = newValue }
    }
}

/// Refusing to talk to a blocked peer, thrown from `pull`.
public struct BlockedPeerError: Error, Equatable, Sendable {
    public let peer: IdentityHash
}

extension MeshClient {
    /// The one network boundary where a block is enforced. Reads `blocked` on every call, so a
    /// block or unblock takes effect at once:
    /// - `deliver`: blocked people are removed from the recipients, except for a record that ends
    ///   our ties and tells them nothing a plain unfriend or removal would not (`mayStillReach`);
    /// - `pull` from a blocked server throws, checked before the call and again when it returns, so
    ///   a reply that arrives after the block is dropped;
    /// - the `serve` responder answers a blocked requester with nothing but what `deliver` would
    ///   still send them (a roster that drops them is usually a nudge, pulled from me); for any
    ///   other request that is `SyncReply.empty`, as any refusal (and never a thumbnail);
    /// - `fetchBlob` from a blocked peer throws, before the call and again when it returns;
    /// - the `serveBlobs` provider is not asked for a blocked requester: the answer is `.refused`,
    ///   the same as for a photo this phone does not hold;
    /// - `incoming`: drops nudges from a blocked sender and inline records whose author is blocked,
    ///   except membership records (`roster`, `leave`), so a blocked owner's changes to a group I am
    ///   in still apply, and a blocked member's leave from a group I own is still answered;
    /// - everything else passes through, including any `MeshEvent` case added later.
    /// Records by a blocked author that reach me from someone else (a pull from a co-member) are
    /// not stopped here: they are stored and hidden by the features.
    public func blocking(_ blocked: BlockedPeople) -> MeshClient {
        var client = self
        let base = self
        client.deliver = { record, recipients in
            let allowed = recipients.filter { !blocked.contains($0) || Self.mayStillReach($0, with: record) }
            guard !allowed.isEmpty else { return }
            await base.deliver(record, allowed)
        }
        client.pull = { request, server in
            guard !blocked.contains(server) else { throw BlockedPeerError(peer: server) }
            let reply = try await base.pull(request, server)
            guard !blocked.contains(server) else { throw BlockedPeerError(peer: server) }
            return reply
        }
        client.serve = { responder in
            await base.serve { request, requester in
                let reply = await responder(request, requester)
                guard let requester, blocked.contains(requester) else { return reply }
                // Nothing, except what `deliver` would still send them: a roster that drops them
                // travels as a nudge, and this is where they pull it.
                return SyncReply(records: reply.records.filter { bytes in
                    RecordEnvelope(storedBytes: bytes).map { Self.mayStillReach(requester, with: $0) } ?? false
                })
            }
        }
        client.fetchBlob = { blob, record, peer, maxBytes, progress in
            guard !blocked.contains(peer) else { throw BlockedPeerError(peer: peer) }
            let bytes = try await base.fetchBlob(blob, record, peer, maxBytes, progress)
            guard !blocked.contains(peer) else { throw BlockedPeerError(peer: peer) }
            return bytes
        }
        client.serveBlobs = { provider in
            await base.serveBlobs { blob, record, requester in
                if let requester, blocked.contains(requester) { return .refused }
                let answer = await provider(blob, record, requester)
                // Blocked while the provider read the file: still nothing.
                if let requester, blocked.contains(requester) { return .refused }
                return answer
            }
        }
        client.incoming = {
            let upstream = base.incoming()
            return AsyncStream { continuation in
                let task = Task {
                    for await event in upstream where !Self.drops(event, blocked: blocked) {
                        continuation.yield(event)
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }
        return client
    }

    /// The only records that still go to a blocked person: the `unfriend` that ends our friendship
    /// (sent as I block a friend), and a `roster` that drops them (my Friends roster after that
    /// unfriend, or their removal from a group I own). Both tell them only what being cut off would.
    static func mayStillReach(_ person: IdentityHash, with record: RecordEnvelope) -> Bool {
        switch record.kind {
        case .unfriend:
            guard let parties = record.scope.parties else { return false }
            return parties.low == person || parties.high == person
        case .roster:
            guard let roster = record.decode(RosterBody.self) else { return false }
            return !roster.body.members.contains(person)
        default:
            return false
        }
    }

    /// Kinds that pass from a blocked person: changes to who is in a circle.
    static let membershipKinds: Set<RecordKind> = [.roster, .leave]

    static func drops(_ event: MeshEvent, blocked: BlockedPeople) -> Bool {
        switch event {
        case let .recordReceived(bytes, _):
            // The header only, unverified: the sync layer verifies what passes. A forged author
            // can only get a record dropped here, never let one through that would not verify.
            guard let header = RecordEnvelope(storedBytes: bytes) else { return false }
            return blocked.contains(header.author) && !membershipKinds.contains(header.kind)
        case let .nudged(_, _, kind, sender):
            return blocked.contains(sender) && !membershipKinds.contains(kind)
        default:
            return false
        }
    }
}

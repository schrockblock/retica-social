import Foundation
import SocialKernel

/// Link request/response over a `MeshRoot` store: the pull side of sync. The host routes every
/// `MeshRoot` delegate through `handle(_:)` (sending back the action it returns, if any) and calls
/// `request` to pull.
///
/// One request = one Link, ALWAYS closed afterwards, whatever the outcome (Nbhd's
/// `performLinkRequest`: an idle ReTiCA link never closes by itself, its keepalives see to that).
/// A link that establishes after its request gave up is closed by `MeshRoot` (no opener waits) or,
/// if it races the give-up, by `handle` (the correlator has no waiter for it).
final class MeshLinkRequests: Sendable {
    let correlator: LinkRequestCorrelator

    /// `sleep` is how request timeouts elapse (default: `Task.sleep`).
    init(sleep: LinkRequestCorrelator.Sleep? = nil) {
        correlator = LinkRequestCorrelator(sleep: sleep)
    }

    /// Resolve the request waiting on `delegate`. Returns an action for the store to send: a close
    /// for an established link nobody waits for any more.
    func handle(_ delegate: MeshRoot.Action.Delegate) -> MeshRoot.Action? {
        switch delegate {
        case let .linkEstablished(linkID, destination):
            return correlator.linkEstablished(linkID: linkID, destination: destination)
                ? nil : .closeLink(linkID: linkID)
        case let .linkFailed(destination):
            correlator.linkFailed(destination: destination)
        case let .responseReceived(linkID, body):
            correlator.responseReceived(linkID: linkID, data: body)
        case let .requestFailed(linkID), let .linkClosed(linkID):
            correlator.requestFailed(linkID: linkID)
        case .packet, .delivered, .peerReachable, .online, .offline, .requestReceived, .blobRequested, .blobResource:
            break
        }
        return nil
    }

    /// Fetch `blob`, which `record` refers to, from `peer` (`BlobWire`): open a Link to its sync
    /// destination, identify (unless `identify` is false), ask, and when it offers a size await the
    /// Resource it sends on that link (no-progress timeout `idleTimeout`). The link is always closed
    /// afterwards. Copied from Nbhd's `performBlobFetch`.
    ///
    /// Throws `BlobFetchError.notHeld` for a refusal, `.busy`, `.tooLarge` for an offer above
    /// `maxBytes` (the Resource is then not awaited), a Resource whose progress shows more, or more
    /// bytes received; `.hashMismatch` when the bytes are not `blob`; `MeshLinkError` when the link,
    /// the reply or the Resource does not come.
    func fetchBlob(
        _ blob: BlobID, record: RecordID, from peer: IdentityHash, maxBytes: Int, timeout: Double,
        idleTimeout: Double = BlobWire.idleTimeout, identify: Bool = true,
        receiver: BlobReceiveCorrelator,
        progress: @escaping @Sendable (Int, Int) -> Void,
        isolation: isolated (any Actor)? = #isolation,
        send: (MeshRoot.Action) -> Void
    ) async throws -> Data {
        let destination = MeshRoot.syncDestination(for: peer)
        let ticket = UUID()
        let linkID: Data
        do {
            linkID = try await correlator.awaitLink(to: destination, timeout: timeout) {
                send(.openLink(destination: destination, ticket: ticket))
            }
        } catch {
            send(.abandonLink(destination: destination, ticket: ticket))
            throw error
        }
        defer {
            receiver.forget(linkID)
            send(.closeLink(linkID: linkID))
        }
        // Collect Resource events on the link BEFORE asking: the Resource may overtake the reply.
        receiver.expect(linkID, maxBytes: maxBytes)
        let reply = try await correlator.awaitResponse(on: linkID, timeout: timeout) {
            if identify { send(.identify(linkID: linkID)) }
            send(.sendBlobRequest(linkID: linkID, blob: blob, record: record))
        }
        let size = try BlobWire.size(offeredIn: reply, maxBytes: maxBytes)
        let bytes = try await receiver.awaitResource(on: linkID, size: size, idleTimeout: idleTimeout,
                                                     progress: progress)
        guard bytes.count <= maxBytes else { throw BlobFetchError.tooLarge }
        progress(bytes.count, bytes.count)
        return try BlobWire.verified(bytes, blob: blob)
    }

    /// Open a Link to `peer`'s sync destination (waiting for a path if none is known), identify
    /// (unless `identify` is false: the server then sees no requester), send `body` on `path`, await
    /// the response body. Each phase may take up to `timeout` seconds. Throws `MeshLinkError` (or
    /// `CancellationError`); the link is closed either way.
    func request(
        path: String, body: Data, to peer: IdentityHash, timeout: Double, identify: Bool = true,
        isolation: isolated (any Actor)? = #isolation,
        send: (MeshRoot.Action) -> Void
    ) async throws -> Data {
        try await request(destination: MeshRoot.syncDestination(for: peer), path: path, body: body,
                          raw: false, timeout: timeout, identify: identify, isolation: isolation, send: send)
    }

    /// The same against any destination hash (a push hub's). `raw`: `body` is sent as is (already
    /// MessagePack) and the response returned as is, instead of the msgpack `.bin` wrap.
    func request(
        destination: Data, path: String, body: Data, raw: Bool, timeout: Double, identify: Bool = true,
        isolation: isolated (any Actor)? = #isolation,
        send: (MeshRoot.Action) -> Void
    ) async throws -> Data {
        let ticket = UUID()
        let linkID: Data
        do {
            linkID = try await correlator.awaitLink(to: destination, timeout: timeout) {
                send(.openLink(destination: destination, ticket: ticket))
            }
        } catch {
            // Timed out, cancelled or failed. Abandoning is per ticket and a no-op once a link or a
            // failure settled it, so it is always safe to send (and must be: a timed-out open may
            // still be outstanding in `MeshRoot`).
            send(.abandonLink(destination: destination, ticket: ticket))
            throw error
        }
        defer { send(.closeLink(linkID: linkID)) }
        return try await correlator.awaitResponse(on: linkID, timeout: timeout) {
            if identify { send(.identify(linkID: linkID)) }
            if raw {
                send(.sendRawRequest(linkID: linkID, path: path, data: body))
            } else {
                send(.sendRequest(linkID: linkID, path: path, body: body))
            }
        }
    }

    /// Fail every outstanding request (the transport stopped).
    func failAll() { correlator.failAll() }
}

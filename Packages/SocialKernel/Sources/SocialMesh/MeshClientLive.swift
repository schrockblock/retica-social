import Foundation
import ReTiCA
import SocialKernel

extension MeshClient {
    /// The live client: a new `MeshRuntime` on the real sockets, STARTED. Use `live(runtime:)` when
    /// the caller must also stop and start the runtime (the app does, on scene-phase changes).
    ///
    /// `keyFor` supplies a sender's 64-byte public key for verifying its nudges; when it returns nil
    /// the key ReTiCA learned from that sender's announce is used.
    @MainActor
    public static func live(
        identity: Identity,
        relays: [MeshRelay],
        keyFor: @escaping @Sendable (IdentityHash) -> Data?
    ) -> MeshClient {
        let runtime = MeshRuntime(identity: identity, relays: relays, keyFor: keyFor)
        runtime.start()
        return live(runtime: runtime)
    }

    /// The `MeshClient` facade over `runtime`, which the caller owns (and starts and stops).
    /// `incoming()` returns a new stream per call; any number of subscribers is supported.
    public static func live(runtime: MeshRuntime) -> MeshClient {
        MeshClient(
            deliver: { record, recipients in await runtime.deliver(record, to: recipients) },
            pull: { request, peer in try await runtime.pull(request, from: peer) },
            serve: { responder in runtime.serve(responder) },
            incoming: { runtime.events() },
            isOnline: { await runtime.isOnline },
            hasPath: { peer in await runtime.hasPath(to: peer) },
            requestPath: { peer in await runtime.requestPath(to: peer) },
            announce: { name in await runtime.announce(name) },
            injectPushed: { packets in await runtime.injectPushed(packets) },
            hubRequest: { destination, path, data in
                try await runtime.hubRequest(destination: destination, path: path, data: data)
            },
            shutdown: { await runtime.shutdown() },
            fetchBlob: { blob, record, peer, maxBytes, progress in
                try await runtime.fetchBlob(blob, record: record, from: peer, maxBytes: maxBytes, progress: progress)
            },
            serveBlobs: { provider in runtime.serveBlobs(provider) }
        )
    }
}

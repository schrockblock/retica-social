import Foundation
import Combine
import ComposableArchitecture
import SocialFeatures
import SocialKernel
import SocialMesh
import SocialNotify
import SocialPush
import SocialStore
import os
#if os(iOS)
import UIKit
#endif

/// The live composition: resolves the shared identity, opens the database, builds the mesh and the
/// store. A store is built only for a ready identity; every other outcome is a plain explanatory
/// screen.
@MainActor
enum AppRuntime {
    enum Launch {
        /// `mesh` is nil under the test host (no network there).
        case ready(StoreOf<AppFeature>, mesh: MeshHost?)
        case problem(title: String, message: String)
    }

    /// Under a test host (`LaunchIdentity.isTestHost`) the keychain, anchor and database are all
    /// in memory and there is no mesh, so tests never read or write the real shared identity or
    /// touch the network.
    static func build(isTestHost: Bool = LaunchIdentity.isTestHost) -> Launch {
        let opened = Result { try openDatabase(atPath: isTestHost ? "" : databasePath()) }
        guard case let .success(db) = opened else {
            if case let .failure(error) = opened {
                return .problem(
                    title: "Your data could not be opened",
                    message: "ReticaSocial could not open its database: \(error.localizedDescription)")
            }
            fatalError("unreachable")
        }
        let anchor: IdentityAnchor = isTestHost ? .inMemory() : .userDefaults()
        let outcome = LaunchIdentity.resolve(
            ops: LaunchIdentity.keychainOps(isTestHost: isTestHost),
            hasLocalData: databaseHasRecords(db),
            anchor: anchor
        )
        switch outcome {
        case let .ready(signer):
            let recordStore = RecordStore.live(db: db)
            let mesh = isTestHost ? nil : MeshHost(signer: signer)
            var initial = AppFeature.State(me: signer.identity, myPublicKey: signer.publicKey)
            #if os(iOS)
            // Push (iOS only; see docs/push-setup.md): registration with the hub and the inbox the
            // notification service extension fills. Never under the test host.
            if !isTestHost {
                initial.push = .social(me: signer.identity, storage: pushStorage())
            }
            #endif
            // Blocking: the rows live in the database; the one set the mesh decorator reads is
            // filled by AppFeature at launch, before sync starts, and on every block and unblock.
            let blockStore = BlockStore.live(db: db)
            let blockedPeople = BlockedPeople()
            // Photos: the files live beside the database; under the test host, in memory.
            let photoFolder: URL? = isTestHost ? nil : try? Self.blobDirectory()
            let blobStore = photoFolder.map { BlobStore.live(db: db, directory: $0) } ?? .inMemory()
            let store = Store(initialState: initial) {
                AppFeature()
                // I published a photo post: keep the mesh up for a while if the app is backgrounded.
                Reduce<AppFeature.State, AppFeature.Action> { _, action in
                    guard case .media(.delegate(.holdForPhotoPost)) = action, let mesh else { return .none }
                    return .run { _ in await mesh.holdAfterPhotoPost() }
                }
            } withDependencies: {
                $0.signer = signer
                $0.recordStore = recordStore
                $0.outboxStore = OutboxStore.live(db: db)
                $0.memberPagingStore = MemberPagingStore.live(db: db)
                $0.blockStore = blockStore
                $0.blockedPeople = blockedPeople
                $0.blobStore = blobStore
                #if os(iOS)
                $0.pushPlatform = .uiKit
                $0.notifySnapshotWriter = isTestHost ? .noop : .appGroup
                #endif
                if let mesh {
                    $0.meshClient = mesh.client.blocking(blockedPeople)
                    $0.peerKeys = mesh.peerKeys
                } else {
                    $0.meshClient = .silent
                }
            }
            mesh?.attach(store)
            return .ready(store, mesh: mesh)
        case .missing:
            return .problem(
                title: "Your Reticulum identity is missing",
                message: "This device has ReticaSocial data, but the identity it belongs to is no longer in the keychain. "
                    + "ReticaSocial will not create a new one, because your friends know you by the old one. "
                    + "Restore the identity from a backup in ReticaMsgr, then reopen ReticaSocial.")
        case let .replaced(expected):
            return .problem(
                title: "Your Reticulum identity has changed",
                message: "This device's ReticaSocial data belongs to identity \(expected.hex), but the keychain now holds a "
                    + "different one. ReticaSocial will not run as a different person. Restore the original identity, "
                    + "then reopen ReticaSocial.")
        case let .failed(reason):
            return .problem(title: "Your Reticulum identity is unavailable", message: reason)
        }
    }

    static let pushLog = Logger(subsystem: SocialConfig.bundleID, category: "push")

    /// The app group's push inbox and settings, shared with the notification service extension. A
    /// process without the app group (a mis-signed build) falls back to temporary storage and says
    /// so: the app and the extension would then use different inboxes. Copied from Nbhd.
    static func pushStorage() -> PushStorage {
        if let storage = PushStorage.appGroup(SocialConfig.appGroupID) { return storage }
        pushLog.error("push storage: app group \(SocialConfig.appGroupID, privacy: .public) unavailable; using temporary storage")
        return .temporary()
    }

    /// `Application Support/ReticaSocial/social.sqlite`, creating the folder if needed.
    static func databasePath() throws -> String {
        try supportDirectory().appendingPathComponent("social.sqlite").path
    }

    /// `Application Support/ReticaSocial/blobs`: the photo files, beside the database. The blob
    /// store creates it when the first photo is stored.
    static func blobDirectory() throws -> URL {
        try supportDirectory().appendingPathComponent("blobs", isDirectory: true)
    }

    /// `Application Support/ReticaSocial`, creating the folder if needed.
    private static func supportDirectory() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let directory = base.appendingPathComponent("ReticaSocial", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

extension AppRuntime.Launch {
    /// The live mesh, when the launch is ready and not under the test host.
    var mesh: MeshHost? {
        guard case let .ready(_, mesh) = self else { return nil }
        return mesh
    }
}

/// The one launch of this process, built on first use: by the SwiftUI app, or by the app delegate
/// when a push launches the app in the background before any scene exists.
@MainActor
enum AppLaunch {
    static let shared = AppRuntime.build()
}

extension MeshClient {
    /// Does nothing and reaches no one: the test host's client.
    static let silent = MeshClient(
        deliver: { _, _ in },
        pull: { _, _ in throw MeshRuntimeError.stopped },
        serve: { _ in },
        incoming: { .finished },
        isOnline: { false },
        hasPath: { _ in false },
        requestPath: { _ in },
        announce: { _ in },
        injectPushed: { _ in },
        hubRequest: { _, _, _ in throw MeshRuntimeError.stopped },
        shutdown: {},
        fetchBlob: { _, _, _, _, _ in throw BlobFetchError.notHeld },
        serveBlobs: { _ in }
    )
}

/// Owns the live `MeshRuntime` for the app's lifetime and gives the store a `MeshClient` that
/// survives the runtime being rebuilt (when the relay list changes).
///
/// - Scene phase: `setActive(true)` starts the runtime, `setActive(false)` stops it (the hub sees
///   the socket close and pushes from then on), unless a photo post's hold is running
///   (`holdAfterPhotoPost`), in which case it stops when the hold ends.
/// - `incoming()` is one stream for the app's lifetime, fed from whichever runtime is current.
/// - The serve responder, the blob provider and the announced name are re-applied to a rebuilt runtime.
/// - `keyFor` reads a lock-guarded snapshot of the public keys the app learned (record authors,
///   scanned codes), so a nudge from someone who has not announced yet still verifies.
@MainActor
final class MeshHost {
    /// The shared identity: signing and transport share one keypair.
    let signer: Signer
    private(set) var runtime: MeshRuntime
    private var isActive = false
    private var displayName: String?
    private var responder: MeshRuntime.Responder?
    private var blobProvider: MeshRuntime.BlobProvider?
    private var forwarding: Task<Void, Never>?
    private var statusPolling: Task<Void, Never>?
    private var relayWatch: AnyCancellable?
    private weak var store: StoreOf<AppFeature>?
    private var relays: [MeshRelay]

    nonisolated let keys = LockIsolated<[IdentityHash: Data]>([:])
    nonisolated let events = EventBroadcast()

    @Shared(.relays) private var sharedRelays: [MeshRelay]

    init(signer: Signer) {
        self.signer = signer
        relays = []
        runtime = MeshRuntime(identity: signer.wrappedIdentity, relays: [])
        relays = sharedRelays
        runtime = makeRuntime()
        forward(from: runtime)
        relayWatch = $sharedRelays.publisher
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] relays in
                MainActor.assumeIsolated { self?.relaysChanged(relays) }
            }
    }

    /// The store the connection status line is reported to.
    func attach(_ store: StoreOf<AppFeature>) {
        self.store = store
        statusPolling?.cancel()
        statusPolling = Task { [weak self] in
            var last: Bool?
            while !Task.isCancelled {
                guard let self else { return }
                let online = self.runtime.isOnline
                if online != last {
                    last = online
                    self.store?.send(.connectionChanged(online))
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Foreground: start (dial, register, announce) and drain what pushes stashed. Background: stop
    /// (close the sockets, so the hub goes dormant and pushes) and say so at once, so nothing is
    /// injected into a stopped runtime on the strength of a stale "online".
    func setActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        if active {
            runtime.start()
            sendPush(.wake)
        } else {
            // A photo post's hold keeps it running; `holdAfterPhotoPost` stops it when that ends.
            stopIfIdle()
        }
    }

    /// How long a push wake keeps a backgrounded app's mesh running.
    static let wakeHold: Duration = .seconds(20)
    /// Push wakes whose hold is still running.
    private var wakeHolds = 0

    /// A push woke the app (or a banner was tapped): start the mesh if the app is in the background,
    /// let it reconnect and drain the inbox (`PushRouting` drains on `transportOnline`), and after
    /// `hold`, if the app is still in the background and no other wake is holding, stop it again so
    /// the hub goes dormant and pushes. A wake during another's hold extends it. Copied from
    /// ReTiCAMsgr's `AppRuntime.pushWake(hold:)`.
    func pushWake(hold: Duration = MeshHost.wakeHold) async {
        if !isActive { runtime.start() }
        sendPush(.wake)
        guard hold > .zero else { return }
        wakeHolds += 1
        try? await Task.sleep(for: hold)
        wakeHolds -= 1
        stopIfIdle()
    }

    /// Photo posts whose hold is still running.
    private var photoHolds = 0

    /// I just published a post with photos: for `hold`, going to the background does not stop the
    /// mesh, so readers who are online (or woken by the push) can fetch the photos from this
    /// phone, which is the only one that has them yet. On iOS a background task asks the system
    /// for that time. When the hold ends and the app is in the background with no other hold
    /// running, the mesh stops as it does after a push wake.
    func holdAfterPhotoPost(_ hold: Duration = MediaLimits.standard.postHold) async {
        guard hold > .zero else { return }
        #if os(iOS)
        let application = UIApplication.shared
        let task = LockIsolated(UIBackgroundTaskIdentifier.invalid)
        let end: @MainActor @Sendable () -> Void = {
            let running = task.withValue { current -> UIBackgroundTaskIdentifier in
                defer { current = .invalid }
                return current
            }
            if running != .invalid { UIApplication.shared.endBackgroundTask(running) }
        }
        // If the system's time runs out first, the task is given back and the app is suspended.
        task.setValue(application.beginBackgroundTask(withName: "photo post") {
            MainActor.assumeIsolated { end() }
        })
        #endif
        photoHolds += 1
        // Locked in the instant after tapping Post: the mesh was stopped before this hold was
        // asked for, so start it again, as a push wake does.
        if !isActive { runtime.start() }
        try? await Task.sleep(for: hold)
        photoHolds -= 1
        stopIfIdle()
        #if os(iOS)
        end()
        #endif
    }

    /// Stops the mesh when the app is in the background and nothing holds it running.
    private func stopIfIdle() {
        guard !isActive, wakeHolds == 0, photoHolds == 0 else { return }
        runtime.stop()
        store?.send(.connectionChanged(false))
    }

    /// Sends `action` to the push child, if the app has one (iOS, not under the test host).
    func sendPush(_ action: PushRouting.Action) {
        guard let store, store.withState({ $0.push != nil }) else { return }
        store.send(.push(action))
    }

    private func makeRuntime() -> MeshRuntime {
        let keys = self.keys
        let runtime = MeshRuntime(
            identity: signer.wrappedIdentity,
            relays: relays.filter(\.enabled),
            displayName: displayName,
            keyFor: { keys.value[$0] })
        if let responder { runtime.serve(responder) }
        if let blobProvider { runtime.serveBlobs(blobProvider) }
        return runtime
    }

    private func forward(from runtime: MeshRuntime) {
        forwarding?.cancel()
        let events = self.events
        let stream = runtime.events()
        forwarding = Task {
            for await event in stream {
                if Task.isCancelled { return }
                events.emit(event)
            }
        }
    }

    /// A new relay list: stop the old runtime, build one on the enabled relays, and carry over the
    /// responder, the name and the foreground state.
    private func relaysChanged(_ new: [MeshRelay]) {
        guard new != relays else { return }
        relays = new
        runtime.stop()
        runtime = makeRuntime()
        forward(from: runtime)
        if isActive { runtime.start() }
    }

    var peerKeys: PeerKeys {
        let keys = self.keys
        return PeerKeys(learn: { learned in
            keys.withValue { $0.merge(learned) { _, new in new } }
        })
    }

    var client: MeshClient {
        MeshClient(
            deliver: { [weak self] record, recipients in await self?.runtime.deliver(record, to: recipients) },
            pull: { [weak self] request, peer in
                guard let runtime = await self?.runtime else { throw MeshRuntimeError.stopped }
                return try await runtime.pull(request, from: peer)
            },
            serve: { [weak self] responder in
                await self?.install(responder)
            },
            incoming: { [events] in events.subscribe() },
            isOnline: { [weak self] in await self?.runtime.isOnline ?? false },
            hasPath: { [weak self] peer in await self?.runtime.hasPath(to: peer) ?? false },
            requestPath: { [weak self] peer in await self?.runtime.requestPath(to: peer) },
            announce: { [weak self] name in await self?.announce(name) },
            injectPushed: { [weak self] packets in await self?.runtime.injectPushed(packets) },
            hubRequest: { [weak self] destination, path, data in
                guard let runtime = await self?.runtime else { throw MeshRuntimeError.stopped }
                return try await runtime.hubRequest(destination: destination, path: path, data: data)
            },
            shutdown: { [weak self] in await self?.runtime.shutdown() },
            fetchBlob: { [weak self] blob, record, peer, maxBytes, progress in
                guard let runtime = await self?.runtime else { throw MeshRuntimeError.stopped }
                return try await runtime.fetchBlob(blob, record: record, from: peer, maxBytes: maxBytes,
                                                   progress: progress)
            },
            serveBlobs: { [weak self] provider in
                await self?.install(blobProvider: provider)
            }
        )
    }

    private func install(_ responder: @escaping MeshRuntime.Responder) {
        self.responder = responder
        runtime.serve(responder)
    }

    private func install(blobProvider: @escaping MeshRuntime.BlobProvider) {
        self.blobProvider = blobProvider
        runtime.serveBlobs(blobProvider)
    }

    private func announce(_ name: String?) {
        displayName = name
        runtime.announce(name)
    }
}

/// One stream of mesh events per subscriber, for the app's lifetime. Events emitted while nobody
/// listens are kept (bounded) for the first subscriber.
final class EventBroadcast: Sendable {
    private struct State {
        var subscribers: [UUID: AsyncStream<MeshEvent>.Continuation] = [:]
        var backlog: [MeshEvent] = []
    }
    private let state = LockIsolated(State())
    private static let backlogLimit = 256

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
}

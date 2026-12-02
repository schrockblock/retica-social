import Foundation
import Testing
import ComposableArchitecture
import ReTiCA
import SocialKernel
import SocialStore
import SocialNotify
import SocialPush
import SocialMeshTestSupport
@testable import SocialFeatures

/// `PushRouting` between `PushFeature` and the mesh. Real reducers (PushRouting, PushFeature,
/// SyncFeature), a real temporary app-group inbox and a real in-memory record store; only the mesh
/// is a stub, recording what it was asked to do.
///
/// Not modelled: the live runtime (`MeshRuntime.injectPushed` decrypting a raw packet into a
/// `.recordReceived` event; here the stub hands the bytes straight to `incoming`), the hub's Link,
/// APNs, the extension, and the app delegate.
@MainActor
@Suite struct PushRoutingTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    let me = Signer.ephemeral()
    let token = Data([0xAB, 0xCD, 0xEF, 0x01])

    /// What the stub mesh was asked to do.
    final class MeshLog: Sendable {
        let hubRequests = LockIsolated<[PendingHubRequest]>([])
        let injected = LockIsolated<[[Data]]>([])
    }

    func mesh(_ log: MeshLog, hubReply: Data) -> MeshClient {
        var mesh = MeshClient()
        mesh.hubRequest = { hub, path, data in
            log.hubRequests.withValue { $0.append(PendingHubRequest(hub: hub, path: path, data: data)) }
            return hubReply
        }
        mesh.injectPushed = { packets in log.injected.withValue { $0.append(packets) } }
        return mesh
    }

    /// The hub's `/register` answer naming `destination`.
    static func registered(_ destination: Data) -> Data {
        MsgPack.encode(.map([.init("ok", .bool(true)), .init("destination_hash", .bin(destination)),
                             .init("expires_at", .uint(1))]))
    }

    func makeStore(_ state: PushRouting.State, mesh: MeshClient) -> TestStoreOf<PushRouting> {
        let store = TestStore(initialState: state) {
            PushRouting()
        } withDependencies: {
            $0.meshClient = mesh
            $0.date = .constant(Self.now)
        }
        store.exhaustivity = .off
        return store
    }

    // MARK: - Registration

    /// Registration attempted while the mesh is offline is held, not sent, and goes out (once) when
    /// the transport comes online. The request watches `reticasocial.sync` for this bundle id.
    @Test func registrationWhileOfflineIsHeldAndSentOnTransportOnline() async throws {
        let log = MeshLog()
        let state = PushRouting.State.social(me: me.identity, storage: .temporary())
        let destination = state.push.destinationHash
        #expect(destination == SocialSyncDestination.hash(forIdentityHash: me.identity.bytes))
        let store = makeStore(state, mesh: mesh(log, hubReply: Self.registered(destination)))

        await store.send(.push(.setHubHex(SocialPushHub.registrationHex)))
        await store.send(.deviceToken(token))
        await store.receive(\.push.delegate.sendRegistration)
        await store.finish()
        await store.skipReceivedActions(strict: false)
        #expect(log.hubRequests.value.isEmpty)
        #expect(store.state.pendingHubRequest != nil)
        #expect(store.state.push.status == .registering)

        await store.send(.transportOnline)
        await store.finish()
        await store.skipReceivedActions(strict: false)
        #expect(log.hubRequests.value == [try expectedRegistration()])
        #expect(store.state.pendingHubRequest == nil)
        #expect(store.state.push.status == .registered(Self.now))

        // Cost guard: a reconnect does not register again.
        await store.send(.connectionChanged(false))
        await store.send(.transportOnline)
        await store.finish()
        await store.skipReceivedActions(strict: false)
        #expect(log.hubRequests.value.count == 1)
    }

    /// Online, the registration goes straight to the hub.
    @Test func registrationWhileOnlineIsSentAtOnce() async throws {
        let log = MeshLog()
        var state = PushRouting.State.social(me: me.identity, storage: .temporary())
        state.isOnline = true
        let store = makeStore(state, mesh: mesh(log, hubReply: Self.registered(state.push.destinationHash)))
        await store.send(.push(.setHubHex(SocialPushHub.registrationHex)))
        await store.send(.deviceToken(token))
        await store.finish()
        await store.skipReceivedActions(strict: false)
        #expect(log.hubRequests.value == [try expectedRegistration()])
        #expect(store.state.push.status == .registered(Self.now))
    }

    /// `/register` at Gaefu's hub for `reticasocial.sync` of this app (sandbox in Debug).
    func expectedRegistration() throws -> PendingHubRequest {
        let hub = try #require(Data(pushHex: "ef92bcaeb90947a9fc2228affabdce13"))
        let data = RegistrationWire.registerRequest(token: token, environment: .sandbox,
                                                    bundleID: "co.lithobyte.ReticaSocial",
                                                    aspects: ["reticasocial", "sync"])
        return PendingHubRequest(hub: hub, path: "/register", data: data)
    }

    // MARK: - Inbox drain

    /// A push wake while online injects what the extension stashed, exactly once, and empties the
    /// inbox; the same packet stashed again (the app delegate re-stashing a push the extension
    /// already handled) is not injected a second time.
    @Test func drainOnWakeInjectsTheStashedPacketsOnce() async throws {
        let log = MeshLog()
        let storage = PushStorage.temporary()
        let packets = [Data(repeating: 1, count: 40), Data(repeating: 2, count: 60)]
        for raw in packets { try storage.inbox.append(raw) }
        var state = PushRouting.State.social(me: me.identity, storage: storage)
        state.isOnline = true
        let store = makeStore(state, mesh: mesh(log, hubReply: Data()))

        await store.send(.wake)
        await store.finish()
        await store.skipReceivedActions(strict: false)
        #expect(log.injected.value == [packets])
        #expect(try storage.inbox.count() == 0)

        try storage.inbox.append(packets[0])
        await store.send(.wake)
        await store.finish()
        await store.skipReceivedActions(strict: false)
        #expect(log.injected.value == [packets])
        #expect(try storage.inbox.count() == 0)
    }

    /// Offline, a wake leaves the packets in the inbox (the stopped runtime would only hold them in
    /// memory); `transportOnline` drains them.
    @Test func wakeWhileOfflineWaitsForTransportOnline() async throws {
        let log = MeshLog()
        let storage = PushStorage.temporary()
        let raw = Data(repeating: 7, count: 50)
        try storage.inbox.append(raw)
        let store = makeStore(.social(me: me.identity, storage: storage), mesh: mesh(log, hubReply: Data()))

        await store.send(.wake)
        await store.send(.push(.drainInbox))   // as `appLaunched` does
        await store.finish()
        await store.skipReceivedActions(strict: false)
        #expect(log.injected.value.isEmpty)
        #expect(try storage.inbox.count() == 1)

        await store.send(.transportOnline)
        await store.finish()
        await store.skipReceivedActions(strict: false)
        #expect(log.injected.value == [[raw]])
        #expect(try storage.inbox.count() == 0)
    }
}

// MARK: - The app root hosts push

/// The whole `AppFeature` with push installed, as the app builds it: notification permission is
/// asked once onboarding is done (not before), and the mesh connecting reaches the push child.
@MainActor
@Suite struct AppPushTests {
    @Test func permissionIsAskedAfterOnboardingAndTheMeshConnectingReachesPush() async throws {
        let me = Signer.ephemeral()
        let fabric = InMemoryFabric()
        let mesh = fabric.register(me.identity)
        let asked = LockIsolated(0)
        let registered = LockIsolated(0)
        var state = AppFeature.State(me: me.identity, myPublicKey: me.publicKey)
        state.push = .social(me: me.identity, storage: .temporary())
        let store = Store(initialState: state) {
            AppFeature()
        } withDependencies: {
            $0.signer = me
            $0.meshClient = mesh
            $0.recordStore = try! RecordStore.inMemory()
            $0.date = .constant(Date(timeIntervalSince1970: 1_800_000_000))
            $0.pushPlatform = PushPlatform(
                requestAuthorization: { asked.withValue { $0 += 1 }; return true },
                registerForRemoteNotifications: { registered.withValue { $0 += 1 } },
                unregisterForRemoteNotifications: {})
        }

        store.send(.task)
        #expect(await poll { await MainActor.run { store.withState { $0.onboarding != nil } } })
        try await Task.sleep(for: .milliseconds(50))
        #expect(asked.value == 0)   // nobody has been asked anything before choosing a name

        store.send(.onboarding(.presented(.binding(.set(\.name, "Ada")))))
        store.send(.onboarding(.presented(.submitTapped)))
        #expect(await poll { registered.value == 1 })
        #expect(asked.value == 1)
        #expect(store.withState { $0.push?.push.destinationHash }
                == SocialSyncDestination.hash(forIdentityHash: me.identity.bytes))
        #expect(store.withState { $0.push?.push.hubHex } == SocialPushHub.registrationHex)

        // The mesh drops and reconnects: the push child learns it is online.
        fabric.setOnline(me.identity, false)
        store.send(.connectionChanged(false))
        #expect(await poll { await MainActor.run { store.withState { $0.push?.isOnline == false } } })
        fabric.setOnline(me.identity, true)
        #expect(await poll { await MainActor.run { store.withState { $0.push?.isOnline == true } } })
    }
}

// MARK: - Push, then live: one record

private struct PushTestBody: Codable, Equatable, Sendable { var text: String }

/// Sync and push side by side, as `AppFeature` hosts them.
@Reducer
struct PushAndSync {
    @ObservableState
    struct State: Equatable {
        var sync: SyncFeature.State
        var push: PushRouting.State
    }

    enum Action {
        case sync(SyncFeature.Action)
        case push(PushRouting.Action)
    }

    var body: some ReducerOf<Self> {
        ComposableArchitecture.Scope(state: \.sync, action: \.sync) { SyncFeature() }
        ComposableArchitecture.Scope(state: \.push, action: \.push) { PushRouting() }
    }
}

@MainActor
@Suite struct PushThenLiveTests {
    /// Ada's public post reaches me first by push (stashed, drained, injected) and later live from
    /// her. I hold it once.
    @Test func samePacketByPushThenLiveIsStoredOnce() async throws {
        let me = Signer.ephemeral()
        let ada = Signer.ephemeral()
        let recordStore = try RecordStore.inMemory()
        let post = try #require(RecordEnvelope(try ada.sign(PushTestBody(text: "hello"), kind: .post,
                                                            scope: .publicLog(ada.identity),
                                                            issuedAt: 1_800_000_000_000)))
        let (incoming, events) = AsyncStream<MeshEvent>.makeStream()
        var mesh = MeshClient()
        mesh.serve = { _ in }
        mesh.incoming = { incoming }
        // The live runtime turns an injected packet for my sync destination into `.recordReceived`
        // with no sender; this stub's "packet" is the record JSON itself.
        mesh.injectPushed = { packets in
            for raw in packets { events.yield(.recordReceived(raw, from: nil)) }
        }
        let storage = PushStorage.temporary()
        try storage.inbox.append(post.bytes)

        let store = TestStore(initialState: PushAndSync.State(
            sync: SyncFeature.State(me: me.identity, friends: [ada.identity]),
            push: .social(me: me.identity, storage: storage))) {
            PushAndSync()
        } withDependencies: {
            $0.meshClient = mesh
            $0.recordStore = recordStore
            $0.continuousClock = TestClock()
            $0.date = .constant(Date(timeIntervalSince1970: 1_800_000_000))
        }
        store.exhaustivity = .off

        await store.send(.sync(.start))
        await store.send(.push(.transportOnline))
        await store.receive(\.sync.delegate.stored, [post])
        #expect(try await recordStore.all(RecordKind.allCases) == [post])
        #expect(try storage.inbox.count() == 0)

        // Later the same record arrives live, from Ada.
        events.yield(.recordReceived(post.bytes, from: ada.identity))
        events.finish()
        await store.finish()
        await store.skipReceivedActions(strict: false)
        #expect(try await recordStore.all(RecordKind.allCases) == [post])
    }
}

import Foundation
import CryptoKit
import ComposableArchitecture
import SocialKernel
import SocialNotify
import SocialPush

/// A push-hub request that arrived while the mesh was offline: sent (and cleared) on the next
/// `transportOnline`. Only the latest is kept; a newer request supersedes an older one. Copied from
/// Nbhd's `PendingHubRequest`.
public struct PendingHubRequest: Equatable, Sendable {
    public var hub: Data
    public var path: String
    public var data: Data

    public init(hub: Data, path: String, data: Data) {
        self.hub = hub
        self.path = path
        self.data = data
    }
}

/// Hosts ReTiCAPush's `PushFeature` and connects it to the mesh: registration over a Link to the
/// hub, and the app-group inbox drained into `MeshClient.injectPushed`. Adapted from Nbhd's
/// `PushRouting.swift` (an `AppReducer` extension there; a child reducer here).
///
/// - Registration (`sendRegistration`) goes to `MeshClient.hubRequest` while the mesh is online.
///   Offline, it is held and sent on the next `transportOnline`. A registration that failed in
///   transit (`hubUnreachableText`, or PushFeature's "hub changed") is retried on `transportOnline`
///   too; a hub refusal is not (the hub counts requests against the identity's rate limit).
/// - Pushed packets are injected only while the mesh is online: the live runtime keeps packets it
///   gets while stopped in memory only, so an inbox entry is deleted only after an online inject,
///   and until then it waits in the inbox for the next drain. Each packet is injected at most once
///   per run, however many drains read it before its entry is gone.
/// - The inbox is drained on launch (`launched`, through `PushFeature.appLaunched`), on
///   `transportOnline`, and on `wake` (a push, a banner tap, the foreground) when online.
@Reducer
public struct PushRouting {
    /// What a hub Link failure reads as (PushFeature's status line).
    public static let hubUnreachableText = "Push hub not reachable"
    /// How many injected packets' hashes are remembered (twice the inbox's capacity).
    static let injectedMemory = 2 * PushInbox.defaultCapacity

    @ObservableState
    public struct State: Equatable {
        public var push: PushFeature.State
        /// The mesh has a connected relay (from `transportOnline` and `connectionChanged`).
        public var isOnline = false
        public var pendingHubRequest: PendingHubRequest?
        /// SHA-256 of the packets handed to the mesh this run, oldest first, at most `injectedMemory`.
        var injected: [Data] = []

        public init(push: PushFeature.State) {
            self.push = push
        }

        /// The app's push state for `me`, inbox and settings in `storage` (the app group).
        public static func social(me: IdentityHash, storage: PushStorage) -> Self {
            State(push: .social(syncDestination: SocialSyncDestination.hash(forIdentityHash: me.bytes), storage: storage))
        }
    }

    public enum Action {
        case push(PushFeature.Action)
        /// Once per run, after onboarding: watch my sync destination at the hub, ask for permission
        /// (iOS prompts only the first time), register, and drain.
        case launched(me: IdentityHash)
        /// The mesh connected (again).
        case transportOnline
        /// The app's runtime reports the mesh's connection state.
        case connectionChanged(Bool)
        /// A push arrived, a banner was tapped, or the app came to the foreground: drain the inbox
        /// now if online (otherwise `transportOnline` will).
        case wake
        case deviceToken(Data)
        case deviceTokenFailed(String)
    }

    @Dependency(\.meshClient) var mesh

    public init() {}

    public var body: some ReducerOf<Self> {
        ComposableArchitecture.Scope(state: \.push, action: \.push) { PushFeature() }
        Reduce { state, action in
            route(&state, action)
        }
    }

    private func route(_ state: inout State, _ action: Action) -> Effect<Action> {
        switch action {
        case let .launched(me):
            state.push.destinationHash = SocialSyncDestination.hash(forIdentityHash: me.bytes)
            return .concatenate(
                .send(.push(.hubChanged(host: SocialPushHub.host, port: SocialPushHub.port))),
                .send(.push(.setHubHex(SocialPushHub.registrationHex))),
                .send(.push(.appLaunched))
            )

        case let .push(.delegate(.sendRegistration(hub, path, data))):
            let request = PendingHubRequest(hub: hub, path: path, data: data)
            guard state.isOnline else {
                state.pendingHubRequest = request
                return .none
            }
            return hubRequest(request)

        case let .push(.delegate(.inject(packets))):
            guard state.isOnline else { return .none }
            var fresh: [Data] = []
            for raw in packets {
                let hash = Data(SHA256.hash(data: raw))
                guard !state.injected.contains(hash) else { continue }
                state.injected.append(hash)
                fresh.append(raw)
            }
            if state.injected.count > Self.injectedMemory {
                state.injected.removeFirst(state.injected.count - Self.injectedMemory)
            }
            let inbox = state.push.storage.inbox
            return .run { [mesh, fresh] _ in
                if !fresh.isEmpty { await mesh.injectPushed(fresh) }
                for raw in packets { _ = try? inbox.remove(raw) }
            }

        case .transportOnline:
            state.isOnline = true
            var effects: [Effect<Action>] = [.send(.push(.drainInbox))]
            if let pending = state.pendingHubRequest {
                state.pendingHubRequest = nil
                effects.append(hubRequest(pending))
            } else if state.push.enabled, case let .failed(reason) = state.push.status, Self.isTransient(reason),
                      let token = state.push.deviceToken {
                // A registration that failed in transit retries once the mesh is back.
                effects.append(.send(.push(.deviceTokenReceived(token))))
            }
            return .merge(effects)

        case let .connectionChanged(online):
            guard online != state.isOnline else { return .none }
            guard online else {
                state.isOnline = false
                return .none
            }
            return .send(.transportOnline)

        case .wake:
            guard state.isOnline else { return .none }
            return .send(.push(.drainInbox))

        case let .deviceToken(token):
            return .send(.push(.deviceTokenReceived(token)))

        case let .deviceTokenFailed(reason):
            return .send(.push(.deviceTokenFailed(reason)))

        case .push:
            return .none
        }
    }

    /// One hub request over the mesh, its outcome reported to `PushFeature`.
    private func hubRequest(_ request: PendingHubRequest) -> Effect<Action> {
        .run { [mesh] send in
            do {
                let response = try await mesh.hubRequest(request.hub, request.path, request.data)
                await send(.push(.registrationResponse(.success(response))))
            } catch {
                await send(.push(.registrationResponse(.failure(RegistrationFailure(Self.hubUnreachableText)))))
            }
        }
    }

    /// A failure the mesh coming back can cure.
    static func isTransient(_ failure: String) -> Bool {
        failure == hubUnreachableText || failure == PushFeature.hubChangedText
    }
}

extension AppFeature {
    /// What the push child hears from the app root, when the app installed one (`state.push` is nil
    /// in tests and previews, and then nothing is sent):
    /// - launch (after onboarding, my records loaded): `launched`, which asks for notification
    ///   permission the first time and drains the inbox;
    /// - the mesh connecting: `transportOnline` (held registration, drain);
    /// - the runtime's connection reports: `connectionChanged`.
    func pushForwarding(_ state: inout State, _ action: Action) -> Effect<Action> {
        guard state.push != nil else { return .none }
        switch action {
        case .recordsLoaded:
            return .send(.push(.launched(me: state.me)))
        case .sync(.mesh(.transportOnline)):
            return .send(.push(.transportOnline))
        case let .connectionChanged(online):
            return .send(.push(.connectionChanged(online)))
        default:
            return .none
        }
    }
}

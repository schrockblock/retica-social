import Foundation
import ReTiCA
import ReTiCAKeychain
import ReTiCAPushCore

/// The notification service extension's pipeline, copied in structure from Nbhd's
/// `NbhdPushHandler`: read the push's raw packets, stash every one in the app-group inbox (the app
/// drains it into `MeshClient.injectPushed` on its next run), then decode those addressed to my
/// `reticasocial.sync` destination and let `NotifyJudge` decide each.
public struct SocialPushHandler: Sendable {
    /// What to do with one push.
    public struct Plan: Equatable, Sendable {
        /// The first banner among the push's packets, or `.silent` if none decided on one.
        public var decision: NotifyDecision
        /// How many raw packets the push carried (all of them were offered to the inbox).
        public var stashed: Int

        public init(decision: NotifyDecision, stashed: Int) {
            self.decision = decision
            self.stashed = stashed
        }
    }

    public var identity: Identity
    public var inbox: PushInbox
    public var loadSnapshot: @Sendable () -> NotifySnapshot?

    public init(identity: Identity, inbox: PushInbox, loadSnapshot: @escaping @Sendable () -> NotifySnapshot?) {
        self.identity = identity
        self.inbox = inbox
        self.loadSnapshot = loadSnapshot
    }

    /// App-group inbox and snapshot, shared-keychain identity. Nil when the process lacks the app
    /// group or the identity cannot be read (absent, locked, or any keychain failure).
    public static func live() -> SocialPushHandler? {
        guard let storage = PushStorage.appGroup(SocialConfig.appGroupID),
              let snapshots = NotifySnapshotStore.appGroup()
        else { return nil }
        return make(keychain: .live, storage: storage, snapshots: snapshots)
    }

    /// `live()` with its edges injectable. Loads the identity read-only from the shared location
    /// (`IdentityKeychain.load`, never `loadOrCreate`, no legacy locations): the extension never
    /// mints or migrates; the app does that on launch.
    public static func make(keychain: KeychainOps, storage: PushStorage,
                            snapshots: NotifySnapshotStore) -> SocialPushHandler? {
        let location = IdentityKeychain.Location(service: SocialConfig.keychainService,
                                                 accessGroup: SocialConfig.keychainAccessGroup)
        guard let identity = IdentityKeychain.load(shared: location, legacy: [], ops: keychain).identity
        else { return nil }
        return SocialPushHandler(identity: identity, inbox: storage.inbox, loadSnapshot: { snapshots.load() })
    }

    /// One decision per packet that decoded (packets that did not decode are left out).
    public func decisions(userInfo: [AnyHashable: Any]) -> [NotifyDecision] {
        decide(packets(stashing: userInfo))
    }

    public func plan(userInfo: [AnyHashable: Any]) -> Plan {
        let packets = packets(stashing: userInfo)
        let first = decide(packets).first { $0 != .silent } ?? .silent
        return Plan(decision: first, stashed: packets.count)
    }

    /// The push's raw packets, each stashed in the inbox first, whatever happens next.
    private func packets(stashing userInfo: [AnyHashable: Any]) -> [Data] {
        guard let packets = try? PushPayload.decode(userInfo), !packets.isEmpty else { return [] }
        for raw in packets { _ = try? inbox.append(raw) }
        return packets
    }

    private func decide(_ packets: [Data]) -> [NotifyDecision] {
        guard !packets.isEmpty else { return [] }
        let snapshot = loadSnapshot()
        return packets.compactMap { raw in
            PushedPacket.decode(raw: raw, identity: identity, snapshot: snapshot)
                .map { NotifyJudge.decide($0, snapshot: snapshot) }
        }
    }
}

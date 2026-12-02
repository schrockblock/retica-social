import Foundation
import ReTiCA
import ReTiCAKeychain
import ReTiCAPushCore

/// The notification service extension's pipeline, copied in structure from Nbhd's
/// `NbhdPushHandler`: read the push's raw packets, stash every one in the app-group inbox (the app
/// drains it into `MeshClient.injectPushed` on its next run), then decode those addressed to my
/// `reticasocial.sync` destination and let `NotifyJudge` decide each.
///
/// Stash first, judge second: the identity is read only after every packet is in the inbox, and a
/// missing or unreadable identity (before first unlock the keychain refuses every read) costs the
/// banner its detail, never the packets. Such a push gets `NotifyJudge.fallback` ("New activity").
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

    public var inbox: PushInbox
    /// Called once per push, after the packets are stashed. Nil when there is no identity or the
    /// keychain cannot be read.
    public var loadIdentity: @Sendable () -> Identity?
    public var loadSnapshot: @Sendable () -> NotifySnapshot?

    public init(inbox: PushInbox, loadIdentity: @escaping @Sendable () -> Identity?,
                loadSnapshot: @escaping @Sendable () -> NotifySnapshot?) {
        self.inbox = inbox
        self.loadIdentity = loadIdentity
        self.loadSnapshot = loadSnapshot
    }

    /// App-group inbox and snapshot, shared-keychain identity. Nil only when the process lacks the
    /// app group (then there is nowhere to stash, and the caller shows the fallback banner).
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
                            snapshots: NotifySnapshotStore) -> SocialPushHandler {
        let location = IdentityKeychain.Location(service: SocialConfig.keychainService,
                                                 accessGroup: SocialConfig.keychainAccessGroup)
        return SocialPushHandler(
            inbox: storage.inbox,
            loadIdentity: { IdentityKeychain.load(shared: location, legacy: [], ops: keychain).identity },
            loadSnapshot: { snapshots.load() })
    }

    public func plan(userInfo: [AnyHashable: Any]) -> Plan {
        let packets = packets(stashing: userInfo)
        guard !packets.isEmpty else { return Plan(decision: .silent, stashed: 0) }
        guard let identity = loadIdentity() else {
            return Plan(decision: NotifyJudge.fallback, stashed: packets.count)
        }
        let first = decide(packets, identity: identity).first { $0 != .silent } ?? .silent
        return Plan(decision: first, stashed: packets.count)
    }

    /// What the extension shows for `decision`. Empty content hides the notification only when the
    /// extension holds `com.apple.developer.usernotifications.filtering`; without it iOS shows the
    /// hub's placeholder instead, so a `.silent` decision becomes `NotifyJudge.fallback`.
    public static func shown(_ decision: NotifyDecision, filteringGranted: Bool) -> NotifyDecision {
        guard decision == .silent, !filteringGranted else { return decision }
        return NotifyJudge.fallback
    }

    /// The push's raw packets, each stashed in the inbox first, whatever happens next.
    private func packets(stashing userInfo: [AnyHashable: Any]) -> [Data] {
        guard let packets = try? PushPayload.decode(userInfo), !packets.isEmpty else { return [] }
        for raw in packets { _ = try? inbox.append(raw) }
        return packets
    }

    /// One decision per packet that decoded (packets that did not decode are left out).
    private func decide(_ packets: [Data], identity: Identity) -> [NotifyDecision] {
        let snapshot = loadSnapshot()
        return packets.compactMap { raw in
            PushedPacket.decode(raw: raw, identity: identity, snapshot: snapshot)
                .map { NotifyJudge.decide($0, snapshot: snapshot) }
        }
    }
}

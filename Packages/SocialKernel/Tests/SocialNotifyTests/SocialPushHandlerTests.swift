import Foundation
import Testing
import ReTiCA
import ReTiCAKeychain
import ReTiCAPushCore
@testable import SocialNotify

@Suite struct SocialPushHandlerTests {
    typealias F = NotifyFixture

    static let location = IdentityKeychain.Location(service: SocialConfig.keychainService,
                                                    accessGroup: SocialConfig.keychainAccessGroup)

    func storage() -> PushStorage { .temporary() }

    func snapshots(_ snapshot: NotifySnapshot?) throws -> NotifySnapshotStore {
        let store = NotifySnapshotStore(directory: FileManager.default.temporaryDirectory
            .appending(path: "social-push-\(UUID().uuidString)", directoryHint: .isDirectory))
        if let snapshot { try store.save(snapshot) }
        return store
    }

    func keychain(holding identity: Identity?) throws -> KeychainOps {
        guard let identity else { return InMemoryKeychain().ops }
        return InMemoryKeychain([Self.location: try #require(identity.privateKey)]).ops
    }

    func userInfo(_ packets: [Data]) -> [AnyHashable: Any] {
        ["aps": ["alert": ["title": "New activity"], "mutable-content": 1],
         "rns": ["v": 1, "packets": packets.map { $0.base64EncodedString() }]]
    }

    func handler(snapshot: NotifySnapshot? = F.snapshot) throws -> (SocialPushHandler, PushInbox) {
        let storage = storage()
        let handler = SocialPushHandler.make(keychain: try keychain(holding: F.me), storage: storage,
                                             snapshots: try snapshots(snapshot))
        return (handler, storage.inbox)
    }

    @Test func identityIsLoadedFromTheSharedKeychainItemWithoutMinting() throws {
        let memory = InMemoryKeychain([Self.location: try #require(F.me.privateKey)])
        let handler = SocialPushHandler.make(keychain: memory.ops, storage: storage(), snapshots: try snapshots(nil))
        #expect(handler.loadIdentity()?.hash == F.me.hash)
        let empty = InMemoryKeychain()
        let none = SocialPushHandler.make(keychain: empty.ops, storage: storage(), snapshots: try snapshots(nil))
        #expect(none.loadIdentity() == nil)
        #expect(empty.item(at: Self.location) == nil)    // nothing minted
    }

    /// Before first unlock the keychain refuses every read (errSecInteractionNotAllowed). The push's
    /// packets must still reach the inbox, stashed BEFORE the identity is read, and the banner is the
    /// content-free fallback.
    @Test func lockedKeychainStillStashesFirstAndShowsNewActivity() throws {
        let memory = InMemoryKeychain([Self.location: try #require(F.me.privateKey)])
        memory.failRead(at: Self.location, status: -25308)
        let storage = storage()
        let inbox = storage.inbox
        let stashedAtRead = LockIsolatedCount()
        memory.onBeforeRead { _ in stashedAtRead.set((try? inbox.count()) ?? -1) }
        let handler = SocialPushHandler.make(keychain: memory.ops, storage: storage, snapshots: try snapshots(F.snapshot))
        let packets = [
            try Variant.groupPost.pushed(by: F.ada, nudge: false),
            try Variant.friendRequest.pushed(by: F.bo, nudge: false),
        ]
        #expect(handler.plan(userInfo: userInfo(packets)) == .init(decision: .banner(title: "New activity", body: ""),
                                                                   stashed: 2))
        #expect(stashedAtRead.value == 2)
        #expect(try inbox.drain() == packets)
    }

    /// No identity in the keychain at all: the same, stashed and "New activity".
    @Test func missingIdentityStillStashesAndShowsNewActivity() throws {
        let storage = storage()
        let handler = SocialPushHandler.make(keychain: try keychain(holding: nil), storage: storage,
                                             snapshots: try snapshots(F.snapshot))
        let packets = [try Variant.reaction.pushed(by: F.ada, nudge: false)]
        #expect(handler.plan(userInfo: userInfo(packets)) == .init(decision: .banner(title: "New activity", body: ""),
                                                                   stashed: 1))
        #expect(try storage.inbox.drain() == packets)
        // A push with nothing to stash stays silent, identity or not.
        #expect(handler.plan(userInfo: userInfo([])) == .init(decision: .silent, stashed: 0))
    }

    /// Every raw packet is stashed (mine, someone else's, garbage); the plan shows the first banner.
    @Test func stashesEveryPacketAndShowsTheFirstBanner() throws {
        let (handler, inbox) = try handler()
        let packets = [
            try Variant.reaction.pushed(by: F.ada, nudge: false),               // silent
            Data([1, 2, 3]),                                                     // garbage
            try Variant.groupPost.pushed(by: F.cy, nudge: false),               // silent: stranger
            try Variant.groupPost.pushed(by: F.ada, nudge: true),               // first banner
            try Variant.friendRequest.pushed(by: F.bo, nudge: false),           // later banner
        ]
        let plan = handler.plan(userInfo: userInfo(packets))
        #expect(plan == .init(decision: .banner(title: "Ada posted in Hill Street", body: ""), stashed: 5))
        #expect(try inbox.drain() == packets)
    }

    @Test func onlySilentPacketsGiveSilentButAreStillStashed() throws {
        let (handler, inbox) = try handler()
        let packets = [
            // Ada's post, but encrypted to someone else's destination.
            try Variant.groupPost.pushed(by: F.ada, nudge: false, to: Identity()),
            try Variant.leave.pushed(by: F.bo, nudge: false),
        ]
        #expect(handler.plan(userInfo: userInfo(packets)) == .init(decision: .silent, stashed: 2))
        #expect(try inbox.drain() == packets)
    }

    /// No snapshot file: a packet that decodes gives "New activity", never content.
    @Test func missingSnapshotGivesNewActivity() throws {
        let (handler, inbox) = try handler(snapshot: nil)
        let packets = [try Variant.groupPost.pushed(by: F.ada, nudge: false)]
        #expect(handler.plan(userInfo: userInfo(packets)) == .init(decision: .banner(title: "New activity", body: ""),
                                                                   stashed: 1))
        #expect(try inbox.count() == 1)
    }

    /// Without the filtering entitlement nothing is ever shown blank: silent becomes "New activity".
    @Test func silentIsShownAsNewActivityUntilFilteringIsGranted() {
        let banner = NotifyDecision.banner(title: "Ada posted", body: "hi")
        #expect(SocialPushHandler.shown(.silent, filteringGranted: false) == .banner(title: "New activity", body: ""))
        #expect(SocialPushHandler.shown(.silent, filteringGranted: true) == .silent)
        #expect(SocialPushHandler.shown(banner, filteringGranted: false) == banner)
        #expect(SocialPushHandler.shown(banner, filteringGranted: true) == banner)
    }

    @Test func undecodableUserInfoStashesNothing() throws {
        let (handler, inbox) = try handler()
        #expect(handler.plan(userInfo: [:]) == .init(decision: .silent, stashed: 0))
        #expect(handler.plan(userInfo: userInfo([])) == .init(decision: .silent, stashed: 0))
        #expect(handler.plan(userInfo: ["rns": ["v": 2, "packets": []]]) == .init(decision: .silent, stashed: 0))
        #expect(try inbox.count() == 0)
    }
}

/// The inbox count seen by the keychain read hook.
private final class LockIsolatedCount: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int?
    func set(_ value: Int) { lock.withLock { stored = value } }
    var value: Int? { lock.withLock { stored } }
}

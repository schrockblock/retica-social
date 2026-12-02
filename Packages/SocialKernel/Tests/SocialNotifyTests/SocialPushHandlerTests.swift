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
        let handler = try #require(SocialPushHandler.make(keychain: try keychain(holding: F.me), storage: storage,
                                                          snapshots: try snapshots(snapshot)))
        return (handler, storage.inbox)
    }

    @Test func noIdentityInTheKeychainGivesNoHandler() throws {
        #expect(SocialPushHandler.make(keychain: try keychain(holding: nil), storage: storage(),
                                       snapshots: try snapshots(F.snapshot)) == nil)
    }

    @Test func identityIsLoadedFromTheSharedKeychainItemWithoutMinting() throws {
        let memory = InMemoryKeychain([Self.location: try #require(F.me.privateKey)])
        let handler = try #require(SocialPushHandler.make(keychain: memory.ops, storage: storage(),
                                                          snapshots: try snapshots(nil)))
        #expect(handler.identity.hash == F.me.hash)
        let empty = InMemoryKeychain()
        #expect(SocialPushHandler.make(keychain: empty.ops, storage: storage(), snapshots: try snapshots(nil)) == nil)
        #expect(empty.item(at: Self.location) == nil)    // nothing minted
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

    @Test func undecodableUserInfoStashesNothing() throws {
        let (handler, inbox) = try handler()
        #expect(handler.plan(userInfo: [:]) == .init(decision: .silent, stashed: 0))
        #expect(handler.plan(userInfo: userInfo([])) == .init(decision: .silent, stashed: 0))
        #expect(handler.plan(userInfo: ["rns": ["v": 2, "packets": []]]) == .init(decision: .silent, stashed: 0))
        #expect(try inbox.count() == 0)
    }
}

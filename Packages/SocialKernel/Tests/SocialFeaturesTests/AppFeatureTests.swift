import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
import SocialStore
@testable import SocialFeatures

extension MeshClient {
    /// Reaches no one and reports nothing: for reducer tests that start sync.
    static let unreachable = MeshClient(
        deliver: { _, _ in },
        pull: { _, peer in throw UnreachableForTests(peer: peer) },
        serve: { _ in },
        incoming: { .finished },
        isOnline: { false },
        hasPath: { _ in false },
        requestPath: { _ in },
        announce: { _ in },
        injectPushed: { _ in },
        hubRequest: { _, _, _ in throw UnreachableForTests(peer: nil) },
        shutdown: {},
        fetchBlob: { _, _, _, _, _ in throw BlobFetchError.notHeld },
        serveBlobs: { _ in }
    )
}

struct UnreachableForTests: Error {
    var peer: IdentityHash?
}

@MainActor
@Suite struct AppFeatureTests {
    let signer = Signer.ephemeral()
    let recordStore: RecordStore
    let now = Date(timeIntervalSince1970: 1_764_547_200)

    init() throws {
        recordStore = try RecordStore.inMemory()
    }

    func makeStore(_ state: AppFeature.State, announced: LockIsolated<[String]> = LockIsolated([])) -> TestStoreOf<AppFeature> {
        var mesh = MeshClient.unreachable
        mesh.announce = { name in announced.withValue { $0.append(name ?? "") } }
        return TestStore(initialState: state) {
            AppFeature()
        } withDependencies: { [signer, recordStore, now] in
            $0.signer = signer
            $0.recordStore = recordStore
            $0.date.now = now
            $0.meshClient = mesh
        }
    }

    func profiles() async throws -> [SignedRecord<ProfileBody>] {
        try await recordStore.records(.publicLog(signer.identity))
            .filter { $0.kind == .profile }
            .compactMap { $0.decode(ProfileBody.self) }
    }

    func store<Body>(_ record: SignedRecord<Body>, receivedAt: UInt64) async throws -> RecordEnvelope {
        let envelope = try #require(RecordEnvelope(record))
        _ = try await recordStore.append(envelope, receivedAt)
        return envelope
    }

    @Test func taskWithNoProfilePresentsOnboarding() async {
        let store = makeStore(AppFeature.State(me: signer.identity))
        await store.send(.task)
        await store.receive(\.profileLoaded) {
            $0.onboarding = OnboardingFeature.State(me: signer.identity)
        }
    }

    @Test func taskWithAProfileSetsTheNameAndLaunches() async throws {
        _ = try await store(try signer.sign(ProfileBody(displayName: "Grace"), kind: .profile,
                                            scope: .publicLog(signer.identity), issuedAt: 5), receivedAt: 5)
        let announced = LockIsolated<[String]>([])
        let store = makeStore(AppFeature.State(me: signer.identity), announced: announced)
        store.exhaustivity = .off
        await store.send(.task)
        await store.receive(\.profileLoaded) {
            $0.displayName = "Grace"
            $0.isLaunched = true
        }
        await store.receive(\.recordsLoaded)
        #expect(store.state.onboarding == nil)
        #expect(store.state.meProfile.profile?.displayName == "Grace")
        await store.finish()
        #expect(announced.value == ["Grace"])
        await store.skipReceivedActions()
    }

    @Test func theNewestProfileWins() async throws {
        for (name, at) in [("Old", UInt64(5)), ("New", 9), ("Middle", 7)] {
            _ = try await store(try signer.sign(ProfileBody(displayName: name), kind: .profile,
                                                scope: .publicLog(signer.identity), issuedAt: at), receivedAt: at)
        }
        let store = makeStore(AppFeature.State(me: signer.identity))
        store.exhaustivity = .off
        await store.send(.task)
        await store.receive(\.profileLoaded) {
            $0.displayName = "New"
        }
        await store.finish()
        await store.skipReceivedActions()
    }

    /// The launch load hands every stored record to Friends and Feed with its stored receipt time,
    /// tells Sync my friends, and gives the feed my friends' Friends circles.
    @Test func launchLoadsStoredRecordsIntoFriendsAndFeed() async throws {
        let me = signer.identity
        let friend = Signer.ephemeral()
        _ = try await store(try signer.sign(ProfileBody(displayName: "Ada"), kind: .profile,
                                            scope: .publicLog(me), issuedAt: 1), receivedAt: 1)
        _ = try await store(try signer.sign(FriendRequestBody(to: friend.identity), kind: .friendRequest,
                                            scope: .direct(me, friend.identity), issuedAt: 10), receivedAt: 10)
        _ = try await store(try friend.sign(FriendAcceptBody(to: me), kind: .friendAccept,
                                            scope: .direct(me, friend.identity), issuedAt: 20), receivedAt: 20)
        let friendsCircle = FriendsCircle.id(of: friend.identity)
        _ = try await store(try friend.sign(RosterBody(circle: friendsCircle, kind: .friends, name: "Friends",
                                                       members: [friend.identity, me], revision: 1),
                                            kind: .roster, scope: .circle(friendsCircle), issuedAt: 21), receivedAt: 21)
        // Issued at 500 but stored at 300: the feed shows it at its receipt time.
        let post = try await store(try friend.sign(PostBody(text: "Hello"), kind: .post,
                                                   scope: .circle(friendsCircle), issuedAt: 500), receivedAt: 300)

        let store = makeStore(AppFeature.State(me: me))
        store.exhaustivity = .off
        await store.send(.task)
        await store.receive(\.profileLoaded)
        await store.receive(\.recordsLoaded)
        #expect(store.state.friends.book.friends == [friend.identity])
        #expect(store.state.sync.friends == [friend.identity])
        #expect(store.state.feed.readable.contains(.circle(friendsCircle)))
        #expect(store.state.feed.items.map(\.id) == [post.id])
        #expect(store.state.feed.items.first?.sortTime == 300)
        #expect(store.state.meProfile.friends == [friend.identity])
        await store.finish()
        await store.skipReceivedActions()
    }

    /// A public group I joined is read by the feed, and a post there I commented on is one of the
    /// notification snapshot's `threads` ("also commented" banners in large groups).
    @Test func aPostIJoinedInAPublicGroupAndCommentedOnIsAThreadInTheSnapshot() async throws {
        let me = signer.identity
        let ada = Signer.ephemeral()
        _ = try await store(try signer.sign(ProfileBody(displayName: "Me"), kind: .profile,
                                            scope: .publicLog(me), issuedAt: 1), receivedAt: 1)
        let (id, nonce) = CircleID.mint(owner: ada.identity)
        _ = try await store(try ada.sign(RosterBody(circle: id, kind: .open, name: "Town square",
                                                    members: [ada.identity], revision: 1, nonce: nonce),
                                         kind: .roster, scope: .circle(id), issuedAt: 10), receivedAt: 10)
        _ = try await store(try signer.sign(JoinBody(circle: id), kind: .join, scope: .circle(id), issuedAt: 20),
                            receivedAt: 20)
        let post = try await store(try ada.sign(PostBody(text: "Market on Sunday"), kind: .post,
                                                scope: .circle(id), issuedAt: 30), receivedAt: 30)
        let other = try await store(try ada.sign(PostBody(text: "Lost cat"), kind: .post,
                                                 scope: .circle(id), issuedAt: 35), receivedAt: 35)
        _ = try await store(try signer.sign(CommentBody(post: post.id, text: "I'll bring apples"), kind: .comment,
                                            scope: .circle(id), issuedAt: 40), receivedAt: 40)

        let store = makeStore(AppFeature.State(me: me))
        store.exhaustivity = .off
        await store.send(.task)
        await store.receive(\.profileLoaded)
        await store.receive(\.recordsLoaded)
        #expect(store.state.groups.groups.ids == [id])
        #expect(Set(store.state.feed.items.map(\.id)) == [post.id, other.id])
        #expect(store.state.notifySnapshot.threads == [post.id.bytes])
        await store.finish()
        await store.skipReceivedActions()
    }

    @Test(arguments: ["  Ada  ", String(repeating: "b", count: 40)])
    func submittingAValidNameAppendsOneVerifiedProfile(raw: String) async throws {
        let expected = raw.trimmingCharacters(in: .whitespaces)
        let store = makeStore(AppFeature.State(me: signer.identity,
                                               onboarding: OnboardingFeature.State(me: signer.identity)))
        store.exhaustivity = .off
        await store.send(.onboarding(.presented(.binding(.set(\.name, raw))))) {
            $0.onboarding?.name = raw
        }
        await store.send(.onboarding(.presented(.submitTapped))) {
            $0.onboarding?.isSaving = true
        }
        await store.receive(\.onboarding.presented.delegate) {
            $0.displayName = expected
            $0.onboarding = nil
            $0.isLaunched = true
        }
        await store.receive(\.recordsLoaded)
        #expect(store.state.meProfile.profile?.displayName == expected)
        await store.finish()
        await store.skipReceivedActions()

        let stored = try await profiles()
        #expect(stored.count == 1)
        let profile = try #require(stored.first)
        #expect(profile.verify())
        #expect(profile.body.displayName == expected)
        #expect(profile.author == signer.identity)
        #expect(profile.scope == .publicLog(signer.identity))
        #expect(profile.issuedAt == 1_764_547_200_000)
    }

    @Test(arguments: ["", "   \n ", String(repeating: "a", count: 41)])
    func anInvalidNameIsRejectedAndAppendsNothing(raw: String) async throws {
        let store = makeStore(AppFeature.State(me: signer.identity,
                                               onboarding: OnboardingFeature.State(me: signer.identity)))
        if !raw.isEmpty {
            await store.send(.onboarding(.presented(.binding(.set(\.name, raw))))) {
                $0.onboarding?.name = raw
            }
        }
        await store.send(.onboarding(.presented(.submitTapped))) {
            $0.onboarding?.error = OnboardingFeature.invalidNameMessage
        }
        #expect(try await recordStore.isEmpty())
    }

    @Test func tabSelection() async {
        let store = makeStore(AppFeature.State(me: signer.identity, displayName: "Ada"))
        await store.send(.tabSelected(.me)) {
            $0.tab = .me
        }
    }

    @Test func connectionChangesShowOnTheMeTab() async {
        let store = makeStore(AppFeature.State(me: signer.identity, displayName: "Ada"))
        await store.send(.connectionChanged(true)) { $0.isOnline = true }
        await store.send(.connectionChanged(false)) { $0.isOnline = false }
    }

    @Test func allReceivedReturnsEachRecordWithItsReceiptTime() async throws {
        let a = try await store(try signer.sign(PostBody(text: "a"), kind: .post,
                                                scope: .publicLog(signer.identity), issuedAt: 7), receivedAt: 70)
        let b = try await store(try signer.sign(PostBody(text: "b"), kind: .post,
                                                scope: .publicLog(signer.identity), issuedAt: 3), receivedAt: 90)
        _ = try await store(try signer.sign(ProfileBody(displayName: "x"), kind: .profile,
                                            scope: .publicLog(signer.identity), issuedAt: 5), receivedAt: 50)
        let posts = try await recordStore.allReceived([.post])
        #expect(posts.map(\.envelope.id) == [b.id, a.id])
        #expect(posts.map(\.receivedAt) == [90, 70])
        #expect(try await recordStore.allReceived([]).isEmpty)
    }
}

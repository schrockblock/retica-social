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

/// Every action that reached `MediaFeature`, in order.
typealias MediaLog = ActionLog<MediaFeature.Action>

/// Actions a test watched go by, in order. (Feature actions are not `Sendable`, so this keeps its
/// own lock instead of a `LockIsolated`.)
final class ActionLog<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var elements: [Element] = []

    func append(_ element: Element) {
        lock.withLock { elements.append(element) }
    }

    func clear() {
        lock.withLock { elements = [] }
    }

    var value: [Element] {
        lock.withLock { elements }
    }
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

    // MARK: - Photos (plan 11, task 4)

    /// A store that also writes down every action that reaches `MediaFeature`. Non-exhaustive:
    /// these tests assert what media is told and what the viewer shows, not what media does next.
    func makeMediaStore(_ state: AppFeature.State? = nil)
        -> (TestStoreOf<AppFeature>, MediaLog) {
        let log = MediaLog()
        let initial = state ?? AppFeature.State(me: signer.identity, displayName: "Me")
        let store = TestStore(initialState: initial) {
            Watched(base: AppFeature()) { action in
                if case let .media(action) = action { log.append(action) }
            }
        } withDependencies: { [signer, recordStore, now] in
            $0.signer = signer
            $0.recordStore = recordStore
            $0.date.now = now
            $0.meshClient = .unreachable
        }
        store.exhaustivity = .off(showSkippedAssertions: false)
        return (store, log)
    }

    func photoPost(_ seeds: [UInt8], text: String = "", by author: Signer, at: UInt64) throws -> RecordEnvelope {
        try #require(RecordEnvelope(try author.sign(
            PostBody(text: text, media: seeds.map { FeedUITestKit.encoded($0).item }),
            kind: .post, scope: .publicLog(author.identity), issuedAt: at)))
    }

    func retract(_ target: RecordEnvelope, by author: Signer, at: UInt64) throws -> RecordEnvelope {
        try #require(RecordEnvelope(try author.sign(RetractBody(target: target.id), kind: .retract,
                                                    scope: target.scope, issuedAt: at)))
    }

    /// What media was told, leaving out what it told itself.
    func told(_ log: MediaLog) -> [MediaFeature.Action] {
        log.value.filter { action in
            switch action {
            case .start, .postStored, .postSeeded, .postsVisible, .photoOpened, .retryTapped, .retracted, .blocked,
                 .peerReachable, .transportOnline, .thumbsArrived:
                return true
            default:
                return false
            }
        }
    }

    @Test func launchStartsMedia() async throws {
        _ = try await store(try signer.sign(ProfileBody(displayName: "Grace"), kind: .profile,
                                            scope: .publicLog(signer.identity), issuedAt: 5), receivedAt: 5)
        let (store, log) = makeMediaStore(AppFeature.State(me: signer.identity))
        await store.send(.task)
        await store.receive(\.recordsLoaded)
        await store.finish()
        await store.skipReceivedActions()
        #expect(told(log).contains(.start))
    }

    @Test func aRetractReachesMedia() async throws {
        let ada = Signer.ephemeral()
        let post = try photoPost([1, 2], by: ada, at: 10)
        let (store, log) = makeMediaStore()
        await store.send(.sync(.delegate(.stored([post]))))
        #expect(told(log).isEmpty)
        await store.send(.sync(.delegate(.stored([try retract(post, by: ada, at: 20)]))))
        #expect(told(log) == [.retracted(post.id)])
    }

    /// A retract that removes nothing here (someone else's, or of a post with no photos) is not
    /// media's business: the photos stay.
    @Test func aRetractThatDoesNotCountDoesNotReachMedia() async throws {
        let ada = Signer.ephemeral()
        let mallory = Signer.ephemeral()
        let post = try photoPost([1], by: ada, at: 10)
        let words = try #require(RecordEnvelope(try ada.sign(PostBody(text: "Words"), kind: .post,
                                                             scope: .publicLog(ada.identity), issuedAt: 11)))
        let (store, log) = makeMediaStore()
        await store.send(.sync(.delegate(.stored([post, words]))))
        await store.send(.sync(.delegate(.stored([
            try retract(post, by: mallory, at: 20),
            try retract(words, by: ada, at: 21),
        ]))))
        #expect(told(log).isEmpty)
        #expect(store.state.feed.items.map(\.id) == [post.id])
    }

    @Test func tappingAPhotoOpensTheViewerAtThatIndexAndAsksForFull() async throws {
        let ada = Signer.ephemeral()
        let post = try photoPost([1, 2, 3], by: ada, at: 10)
        let items = [1, 2, 3].map { FeedUITestKit.encoded($0).item }
        let (store, log) = makeMediaStore()
        await store.send(.sync(.delegate(.stored([post]))))
        await store.send(.feed(.photoTapped(post.id, index: 2)))
        await store.receive(\.feed.delegate.openPhoto)
        #expect(store.state.viewer == AppFeature.PhotoViewer(post: post.id, items: items, index: 2))
        #expect(told(log) == [.photoOpened(post.id, index: 2)])

        // Swiping to another photo asks for that one's full size; swiping back to one already
        // asked for asks again (media knows what it holds).
        await store.send(.viewerPaged(0))
        #expect(store.state.viewer?.index == 0)
        #expect(told(log) == [.photoOpened(post.id, index: 2), .photoOpened(post.id, index: 0)])
        // Settling on the same photo, or a photo that is not there, asks for nothing.
        await store.send(.viewerPaged(0))
        await store.send(.viewerPaged(3))
        #expect(store.state.viewer?.index == 0)
        #expect(told(log).count == 2)

        await store.send(.viewerClosed)
        #expect(store.state.viewer == nil)
    }

    @Test func aPhotoThatIsNotThereOpensNothing() async throws {
        let ada = Signer.ephemeral()
        let post = try photoPost([1], by: ada, at: 10)
        let (store, log) = makeMediaStore()
        await store.send(.sync(.delegate(.stored([post]))))
        await store.send(.photoTapped(post.id, index: 1))
        await store.send(.photoTapped(RecordID(unchecked: Data(repeating: 9, count: RecordID.length)), index: 0))
        #expect(store.state.viewer == nil)
        #expect(told(log).isEmpty)
    }

    @Test func visiblePhotoPostsReachMedia() async throws {
        let ada = Signer.ephemeral()
        let first = try photoPost([1], by: ada, at: 30)
        let second = try photoPost([2], by: ada, at: 20)
        let (store, log) = makeMediaStore()
        await store.send(.sync(.delegate(.stored([first, second]))))
        await store.send(.feed(.postsVisible([first.id])))
        await store.receive(\.feed.delegate.postsVisible)
        #expect(told(log) == [.postsVisible([first.id, second.id])])
    }

    /// The post in the viewer is retracted while I am looking at it: the viewer closes.
    @Test func retractingTheViewedPostClosesTheViewer() async throws {
        let ada = Signer.ephemeral()
        let post = try photoPost([1], by: ada, at: 10)
        let other = try photoPost([2], by: ada, at: 11)
        let (store, _) = makeMediaStore()
        await store.send(.sync(.delegate(.stored([post, other]))))
        await store.send(.photoTapped(post.id, index: 0))
        #expect(store.state.viewer?.post == post.id)
        await store.send(.sync(.delegate(.stored([try retract(other, by: ada, at: 20)]))))
        #expect(store.state.viewer?.post == post.id)
        await store.send(.sync(.delegate(.stored([try retract(post, by: ada, at: 21)]))))
        #expect(store.state.viewer == nil)
    }

    /// The screens read photo bytes through the shared `PhotoReader`; starting the app points it
    /// at the blob store the app's store was given.
    @Test func startingHandsTheScreensTheBlobStore() async throws {
        let blobs = BlobStore.inMemory()
        let post = try photoPost([1], by: signer, at: 10)
        let bytes = Data([9, 8, 7])
        let id = try await blobs.put(bytes, "thumb", post.id, signer.identity, true)
        let reader = PhotoReader()
        #expect(await reader.data(id) == nil)

        let store = TestStore(initialState: AppFeature.State(me: signer.identity)) {
            AppFeature()
        } withDependencies: { [signer, recordStore, now] in
            $0.signer = signer
            $0.recordStore = recordStore
            $0.date.now = now
            $0.meshClient = .unreachable
            $0.blobStore = blobs
            $0.photoReader = reader
        }
        store.exhaustivity = .off(showSkippedAssertions: false)
        await store.send(.task)
        #expect(await reader.data(id) == bytes)
        #expect(await reader.data(Data(repeating: 0, count: 32)) == nil)
        await reader.shown(id, at: 77)
        #expect(await blobs.rows().map(\.lastShown) == [77])
        await store.finish()
        await store.skipReceivedActions()
    }

    @Test func aStoredPhotoPostReachesMedia() async throws {
        let ada = Signer.ephemeral()
        let post = try photoPost([1], by: ada, at: 10)
        let (store, log) = makeMediaStore()
        await store.send(.sync(.delegate(.thumbsArrived([Data([1, 2, 3])]))))
        await store.send(.sync(.delegate(.postStored(post.id, from: ada.identity))))
        await store.finish()
        await store.skipReceivedActions()
        #expect(told(log) == [.thumbsArrived([Data([1, 2, 3])]), .postStored(post.id, from: ada.identity)])
    }

    /// A photo post that came straight from its author in a large public group: media is told to
    /// seed it, after it was told the post was stored.
    @Test func aSeededPhotoPostReachesMedia() async throws {
        let ada = Signer.ephemeral()
        let post = try photoPost([1], by: ada, at: 10)
        let (store, log) = makeMediaStore()
        await store.send(.sync(.delegate(.postStored(post.id, from: ada.identity))))
        await store.send(.sync(.delegate(.photoPostSeeded(post.id))))
        await store.finish()
        await store.skipReceivedActions()
        #expect(told(log) == [.postStored(post.id, from: ada.identity), .postSeeded(post.id)])
    }

    @Test func reachabilityAndBlocksReachMedia() async throws {
        let ada = Signer.ephemeral()
        let (store, log) = makeMediaStore()
        await store.send(.sync(.mesh(.peerReachable(ada.identity))))
        await store.send(.sync(.mesh(.transportOnline)))
        await store.send(.meProfile(.delegate(.block(ada.identity))))
        await store.finish()
        await store.skipReceivedActions()
        #expect(told(log) == [.peerReachable(ada.identity), .transportOnline, .blocked(ada.identity)])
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

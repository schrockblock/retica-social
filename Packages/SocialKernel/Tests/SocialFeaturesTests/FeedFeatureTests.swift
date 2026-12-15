import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
@testable import SocialFeatures

@MainActor
@Suite struct FeedFeatureTests {
    let signer = Signer.ephemeral()
    let ada = Signer.ephemeral()
    let bob = Signer.ephemeral()
    var me: IdentityHash { signer.identity }
    let now = FeedUITestKit.nowMillis

    /// Non-exhaustive: these tests assert what the person sees (the items, the open post) and what
    /// is handed up, not every intermediate field of the fold's raw material.
    func makeStore(_ state: FeedFeature.State) -> TestStoreOf<FeedFeature> {
        let store = TestStore(initialState: state) {
            FeedFeature()
        } withDependencies: { [signer] in
            $0.signer = signer
            $0.date.now = FeedUITestKit.now
        }
        store.exhaustivity = .off(showSkippedAssertions: false)
        return store
    }

    /// Ada and Bob are my friends: I can read their Friends circles.
    func feedState() -> FeedFeature.State {
        FeedFeature.State(me: me, readable: [FeedUITestKit.friends(ada.identity), FeedUITestKit.friends(bob.identity)])
    }

    func post(_ text: String, by author: Signer, in scope: SocialKernel.Scope? = nil, issuedAt: UInt64) throws -> RecordEnvelope {
        try FeedUITestKit.envelope(PostBody(text: text), kind: .post,
                                   scope: scope ?? FeedUITestKit.friends(author.identity), issuedAt: issuedAt, by: author)
    }

    func receiveFeedPublish(_ store: TestStoreOf<FeedFeature>) async -> RecordEnvelope? {
        var published: RecordEnvelope?
        await store.receive({ action in
            guard case let .delegate(.publish(envelope)) = action else { return false }
            published = envelope
            return true
        })
        return published
    }

    @Test func myNewPostAppearsFirstAtOnceAndIsHandedUp() async throws {
        let store = makeStore(feedState())
        let older = try post("Morning", by: ada, issuedAt: now - 60_000)
        await store.send(.recordsStored([ReceivedRecord(older, receivedAt: now - 60_000)]))
        #expect(store.state.items.map(\.text) == ["Morning"])

        await store.send(.composer(.binding(.set(\.text, "  Hello friends  "))))
        await store.send(.composer(.postTapped)) {
            $0.composer.text = ""
        }
        let published = try #require(await receiveFeedPublish(store))
        #expect(published.scope == FeedUITestKit.friends(me))
        #expect(store.state.items.map(\.text) == ["Hello friends", "Morning"])
        #expect(store.state.items.first?.id == published.id)
        #expect(store.state.items.first?.author == me)
    }

    @Test func aFutureDatedPostDoesNotSortAboveANewerReceivedOne() async throws {
        let store = makeStore(feedState())
        let dayAhead = try post("From the future", by: ada, issuedAt: now + 86_400_000)
        let newer = try post("Just now", by: bob, issuedAt: now - 1_000)
        await store.send(.recordsStored([
            ReceivedRecord(dayAhead, receivedAt: now - 5_000),
            ReceivedRecord(newer, receivedAt: now - 1_000),
        ]))
        #expect(store.state.items.map(\.text) == ["Just now", "From the future"])
    }

    @Test func recordsArrivingInSeveralBatchesAreMergedAndDeduplicated() async throws {
        let store = makeStore(feedState())
        // "One" claims a future time; it was first received before "Two", so it sorts below it.
        // Seeing it again later must not move it up: the earlier receipt counts.
        let first = try post("One", by: ada, issuedAt: now + 10_000)
        let second = try post("Two", by: bob, issuedAt: now - 2_000)
        await store.send(.recordsStored([ReceivedRecord(first, receivedAt: now - 3_000)]))
        await store.send(.recordsStored([ReceivedRecord(second, receivedAt: now - 2_000),
                                         ReceivedRecord(first, receivedAt: now)]))
        #expect(store.state.items.map(\.text) == ["Two", "One"])
        #expect(store.state.items.count == 2)
    }

    // MARK: - Bans in public groups (plan 10, task 5)

    @Test func aBannedAuthorsPostsInThatGroupAreHidden() async throws {
        let square = CircleID(unchecked: Data(repeating: 9, count: CircleID.length))
        let store = makeStore(FeedFeature.State(me: me, readable: [.circle(square)]))
        let adas = try post("Ada in the square", by: ada, in: .circle(square), issuedAt: now - 2_000)
        let bobs = try post("Bob in the square", by: bob, in: .circle(square), issuedAt: now - 1_000)
        await store.send(.recordsStored([ReceivedRecord(adas, receivedAt: now - 2_000),
                                         ReceivedRecord(bobs, receivedAt: now - 1_000)]))
        #expect(store.state.items.map(\.text) == ["Bob in the square", "Ada in the square"])
        await store.send(.bannedChanged([square: [ada.identity]]))
        #expect(store.state.items.map(\.text) == ["Bob in the square"])
        // Lifted: back again.
        await store.send(.bannedChanged([:]))
        #expect(store.state.items.map(\.text) == ["Bob in the square", "Ada in the square"])
    }

    @Test func theirPostsElsewhereStillShow() async throws {
        let square = CircleID(unchecked: Data(repeating: 9, count: CircleID.length))
        let other = CircleID(unchecked: Data(repeating: 10, count: CircleID.length))
        var state = feedState()
        state.readable.formUnion([.circle(square), .circle(other)])
        let store = makeStore(state)
        await store.send(.bannedChanged([square: [ada.identity]]))
        await store.send(.recordsStored([
            ReceivedRecord(try post("In the square", by: ada, in: .circle(square), issuedAt: now - 4_000), receivedAt: now - 4_000),
            ReceivedRecord(try post("Friends post", by: ada, issuedAt: now - 3_000), receivedAt: now - 3_000),
            ReceivedRecord(try post("Public post", by: ada, in: .publicLog(ada.identity), issuedAt: now - 2_000),
                           receivedAt: now - 2_000),
            ReceivedRecord(try post("Other group", by: ada, in: .circle(other), issuedAt: now - 1_000), receivedAt: now - 1_000),
        ]))
        #expect(store.state.items.map(\.text) == ["Other group", "Public post", "Friends post"])
    }

    @Test func losingAScopeRemovesItsPosts() async throws {
        let store = makeStore(feedState())
        let adas = try post("Ada's", by: ada, issuedAt: now - 2_000)
        let bobs = try post("Bob's", by: bob, issuedAt: now - 1_000)
        let bobsPublic = try post("Bob in public", by: bob, in: .publicLog(bob.identity), issuedAt: now - 500)
        await store.send(.recordsStored([
            ReceivedRecord(adas, receivedAt: now - 2_000),
            ReceivedRecord(bobs, receivedAt: now - 1_000),
            ReceivedRecord(bobsPublic, receivedAt: now - 500),
        ]))
        #expect(store.state.items.map(\.text) == ["Bob in public", "Bob's", "Ada's"])

        // I am no longer in Bob's Friends circle: his Friends post goes, his public one stays.
        await store.send(.readableChanged([FeedUITestKit.friends(ada.identity)]))
        #expect(store.state.items.map(\.text) == ["Bob in public", "Ada's"])

        // And back again.
        await store.send(.readableChanged([FeedUITestKit.friends(ada.identity), FeedUITestKit.friends(bob.identity)]))
        #expect(store.state.items.map(\.text) == ["Bob in public", "Bob's", "Ada's"])
    }

    @Test func losingTheScopeOfTheOpenPostClosesIt() async throws {
        let store = makeStore(feedState())
        let bobs = try post("Bob's", by: bob, issuedAt: now - 1_000)
        await store.send(.recordsStored([ReceivedRecord(bobs, receivedAt: now - 1_000)]))
        await store.send(.postTapped(bobs.id))
        #expect(store.state.detail?.item.id == bobs.id)
        await store.send(.readableChanged([]))
        #expect(store.state.items.isEmpty)
        #expect(store.state.detail == nil)
    }

    @Test func aCommentFromTheOpenPostAppearsUnderItInThePostsScope() async throws {
        let store = makeStore(feedState())
        let adas = try post("Ada's", by: ada, issuedAt: now - 1_000)
        await store.send(.recordsStored([ReceivedRecord(adas, receivedAt: now - 1_000)]))
        await store.send(.postTapped(adas.id))
        await store.send(.detail(.presented(.binding(.set(\.commentDraft, "Nice")))))
        await store.send(.detail(.presented(.commentSubmitted)))
        let published = try #require(await receiveFeedPublish(store))
        #expect(published.kind == .comment)
        #expect(published.scope == adas.scope)
        #expect(store.state.items[id: adas.id]?.comments.map(\.text) == ["Nice"])
        #expect(store.state.detail?.item.comments.map(\.text) == ["Nice"])
    }

    @Test func reactingShowsMyReactionOnTheCard() async throws {
        let store = makeStore(feedState())
        let adas = try post("Ada's", by: ada, issuedAt: now - 1_000)
        await store.send(.recordsStored([ReceivedRecord(adas, receivedAt: now - 1_000)]))
        await store.send(.postTapped(adas.id))
        await store.send(.detail(.presented(.reactionTapped("😮"))))
        let published = try #require(await receiveFeedPublish(store))
        #expect(published.scope == adas.scope)
        #expect(store.state.items[id: adas.id]?.myReaction == "😮")
        #expect(store.state.items[id: adas.id]?.reactions == ["😮": 1])
    }

    @Test func deletingMyPostPublishesARetractAndRemovesIt() async throws {
        let store = makeStore(feedState())
        let adas = try post("Ada's", by: ada, issuedAt: now - 5_000)
        let mine = try post("Mine", by: signer, in: .publicLog(me), issuedAt: now - 1_000)
        await store.send(.recordsStored([ReceivedRecord(adas, receivedAt: now - 5_000),
                                         ReceivedRecord(mine, receivedAt: now - 1_000)]))
        #expect(store.state.items.map(\.text) == ["Mine", "Ada's"])

        await store.send(.postTapped(mine.id))
        await store.send(.detail(.presented(.deleteTapped(mine.id))))
        #expect(store.state.detail?.confirmDelete != nil)
        await store.send(.detail(.presented(.confirmDelete(.presented(.delete(mine.id))))))
        let published = try #require(await receiveFeedPublish(store))
        #expect(published.kind == .retract)
        #expect(published.scope == .publicLog(me))
        #expect(published.decode(RetractBody.self)?.body.target == mine.id)
        #expect(store.state.items.map(\.text) == ["Ada's"])
        #expect(store.state.detail == nil)
    }

    /// Card buttons (spec "Buttons"): Comment opens the page with the field focused; React (which
    /// sends `postTapped`) and the card itself open it without.
    @Test func commentTappedOpensThePostWithTheFieldFocused() async throws {
        let store = makeStore(feedState())
        let adas = try post("Ada's", by: ada, issuedAt: now - 1_000)
        await store.send(.recordsStored([ReceivedRecord(adas, receivedAt: now - 1_000)]))

        await store.send(.commentTapped(RecordID(unchecked: Data(repeating: 7, count: RecordID.length))))
        #expect(store.state.detail == nil)

        await store.send(.commentTapped(adas.id))
        #expect(store.state.detail?.item.id == adas.id)
        #expect(store.state.detail?.focusComment == true)
        #expect(store.state.detail?.people == store.state.people)

        await store.send(.detail(.dismiss))
        await store.send(.postTapped(adas.id))
        #expect(store.state.detail?.item.id == adas.id)
        #expect(store.state.detail?.focusComment == false)
    }

    @Test func pullToRefreshAsksForACatchUp() async {
        let store = makeStore(feedState())
        await store.send(.refreshPulled)
        await store.receive(\.delegate.catchUp)
    }

    @Test func tappingAnAuthorOpensTheirProfile() async throws {
        let store = makeStore(feedState())
        await store.send(.authorTapped(ada.identity))
        await store.receive(\.delegate.openProfile, ada.identity)

        let adas = try post("Ada's", by: ada, issuedAt: now - 1_000)
        await store.send(.recordsStored([ReceivedRecord(adas, receivedAt: now - 1_000)]))
        await store.send(.postTapped(adas.id))
        await store.send(.detail(.presented(.authorTapped(bob.identity))))
        await store.receive(\.delegate.openProfile, bob.identity)
    }

    // MARK: - Photos (plan 11, task 4)

    /// A store that also writes down everything the feed hands up.
    func makeLoggedStore(_ state: FeedFeature.State, limits: MediaLimits = .standard)
        -> (TestStoreOf<FeedFeature>, ActionLog<FeedFeature.Action.Delegate>) {
        let log = ActionLog<FeedFeature.Action.Delegate>()
        let store = TestStore(initialState: state) {
            Watched(base: FeedFeature()) { action in
                if case let .delegate(delegate) = action { log.append(delegate) }
            }
        } withDependencies: { [signer] in
            $0.signer = signer
            $0.date.now = FeedUITestKit.now
            $0.mediaLimits = limits
        }
        store.exhaustivity = .off(showSkippedAssertions: false)
        return (store, log)
    }

    func photoPost(_ seeds: [UInt8], text: String = "", by author: Signer, issuedAt: UInt64) throws -> RecordEnvelope {
        try FeedUITestKit.envelope(PostBody(text: text, media: seeds.map { FeedUITestKit.encoded($0).item }),
                                   kind: .post, scope: FeedUITestKit.friends(author.identity),
                                   issuedAt: issuedAt, by: author)
    }

    /// Newest first: photo, text, photo, photo, photo, photo.
    func mixedFeed(_ store: TestStoreOf<FeedFeature>) async throws -> (photos: [RecordEnvelope], text: RecordEnvelope) {
        let p1 = try photoPost([1], by: ada, issuedAt: now - 1_000)
        let text = try post("Words", by: bob, issuedAt: now - 2_000)
        let p2 = try photoPost([2], by: ada, issuedAt: now - 3_000)
        let p3 = try photoPost([3], by: bob, issuedAt: now - 4_000)
        let p4 = try photoPost([4], by: ada, issuedAt: now - 5_000)
        let p5 = try photoPost([5], by: bob, issuedAt: now - 6_000)
        let all = [p1, text, p2, p3, p4, p5]
        await store.send(.recordsStored(all.map { ReceivedRecord($0, receivedAt: $0.issuedAt) }))
        #expect(store.state.items.map(\.id) == all.map(\.id))
        return ([p1, p2, p3, p4, p5], text)
    }

    @Test func aPhotoPostShowsItsPhotosInTheFeed() async throws {
        let store = makeStore(feedState())
        let withPhotos = try photoPost([1, 2], text: "Two", by: ada, issuedAt: now - 1_000)
        await store.send(.recordsStored([ReceivedRecord(withPhotos, receivedAt: now - 1_000)]))
        #expect(store.state.items.first?.media == [FeedUITestKit.encoded(1).item, FeedUITestKit.encoded(2).item])
    }

    @Test func visiblePostsAreReportedWithTheNextTwoPhotoPosts() async throws {
        let (store, log) = makeLoggedStore(feedState())
        let feed = try await mixedFeed(store)
        // On screen: the second photo post (the screen reports them in no particular order).
        await store.send(.postsVisible([feed.photos[1].id]))
        #expect(log.value == [.postsVisible([feed.photos[1], feed.photos[2], feed.photos[3]].map(\.id))])

        log.clear()
        await store.send(.postsVisible([feed.photos[3].id, feed.photos[0].id]))
        // Both visible ones in feed order, then the one photo post left below the lower of them.
        #expect(log.value == [.postsVisible([feed.photos[0], feed.photos[3], feed.photos[4]].map(\.id))])
    }

    /// The number of posts fetched ahead is `MediaLimits.prefetchBelow`.
    @Test func theLookAheadIsTheLimitsNumber() async throws {
        var limits = MediaLimits.standard
        limits.prefetchBelow = 1
        let (store, log) = makeLoggedStore(feedState(), limits: limits)
        let feed = try await mixedFeed(store)
        await store.send(.postsVisible([feed.photos[0].id]))
        #expect(log.value == [.postsVisible([feed.photos[0], feed.photos[1]].map(\.id))])
    }

    @Test func textPostsAreNotReported() async throws {
        let (store, log) = makeLoggedStore(feedState())
        let feed = try await mixedFeed(store)
        // Only a text post on screen: nothing is asked for, not even the photo posts below it.
        await store.send(.postsVisible([feed.text.id]))
        #expect(log.value.isEmpty)
        // A text post beside a photo post: only photo posts are named.
        await store.send(.postsVisible([feed.text.id, feed.photos[0].id]))
        #expect(log.value == [.postsVisible([feed.photos[0], feed.photos[1], feed.photos[2]].map(\.id))])
    }

    @Test func tappingAPhotoAsksForTheViewerAtThatPhoto() async throws {
        let (store, log) = makeLoggedStore(feedState())
        let withPhotos = try photoPost([1, 2, 3], by: ada, issuedAt: now - 1_000)
        let plain = try post("Words", by: bob, issuedAt: now - 2_000)
        await store.send(.recordsStored([withPhotos, plain].map { ReceivedRecord($0, receivedAt: $0.issuedAt) }))
        await store.send(.photoTapped(withPhotos.id, index: 2))
        #expect(log.value == [.openPhoto(withPhotos.id, index: 2)])

        // No such photo, a text post, a post not in the feed: nothing opens.
        log.clear()
        await store.send(.photoTapped(withPhotos.id, index: 3))
        await store.send(.photoTapped(withPhotos.id, index: -1))
        await store.send(.photoTapped(plain.id, index: 0))
        await store.send(.photoTapped(RecordID(unchecked: Data(repeating: 9, count: RecordID.length)), index: 0))
        #expect(log.value.isEmpty)
    }

    /// The open post reports itself and its taps through the feed.
    @Test func theOpenPostsPhotosGoThroughTheFeed() async throws {
        let (store, log) = makeLoggedStore(feedState())
        let withPhotos = try photoPost([1, 2], by: ada, issuedAt: now - 1_000)
        await store.send(.recordsStored([ReceivedRecord(withPhotos, receivedAt: now - 1_000)]))
        await store.send(.postTapped(withPhotos.id))
        await store.send(.detail(.presented(.postsVisible([withPhotos.id]))))
        await store.send(.detail(.presented(.photoTapped(withPhotos.id, index: 1))))
        #expect(log.value == [.postsVisible([withPhotos.id]), .openPhoto(withPhotos.id, index: 1)])
    }

    @Test func profilesInStoredRecordsNameThePrompt() async throws {
        let store = makeStore(feedState())
        #expect(store.state.prompt == "What's on your mind, \(People.shortID(me))?")
        let profile = try FeedUITestKit.envelope(ProfileBody(displayName: "Grace"), kind: .profile,
                                                 scope: .publicLog(me), issuedAt: now, by: signer)
        await store.send(.recordsStored([ReceivedRecord(profile, receivedAt: now)]))
        #expect(store.state.prompt == "What's on your mind, Grace?")
    }

    @Test func groupsReachTheComposerAndTheBadges() async throws {
        let group = Circle(id: CircleID(unchecked: Data(repeating: 8, count: CircleID.length)), kind: .group,
                           owner: ada.identity, name: "Hikers", members: [ada.identity, me], revision: 1)
        let store = makeStore(FeedFeature.State(me: me, readable: [.circle(group.id)]))
        await store.send(.groupsChanged([group]))
        await store.receive(\.composer.groupsChanged)
        #expect(store.state.composer.choices.map(\.label) == ["Public", "Friends", "Hikers"])
        let inGroup = try post("Trail tomorrow", by: ada, in: .circle(group.id), issuedAt: now - 1_000)
        await store.send(.recordsStored([ReceivedRecord(inGroup, receivedAt: now - 1_000)]))
        let item = try #require(store.state.items.first)
        #expect(store.state.audienceLabel(for: item) == "Hikers")
    }
}

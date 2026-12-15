import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
@testable import SocialFeatures

@MainActor
@Suite struct PostDetailFeatureTests {
    let signer = Signer.ephemeral()
    let friend = Signer.ephemeral()
    var me: IdentityHash { signer.identity }

    func makeStore(_ state: PostDetailFeature.State) -> TestStoreOf<PostDetailFeature> {
        TestStore(initialState: state) {
            PostDetailFeature()
        } withDependencies: { [signer] in
            $0.signer = signer
            $0.date.now = FeedUITestKit.now
        }
    }

    func receivePublish(_ store: TestStoreOf<PostDetailFeature>) async -> RecordEnvelope? {
        var published: RecordEnvelope?
        await store.receive({ action in
            guard case let .delegate(.publish(envelope)) = action else { return false }
            published = envelope
            return true
        })
        return published
    }

    /// My friend's post, in my friend's Friends circle (not mine).
    func friendsPost(myReaction: String? = nil, comments: [FeedComment] = []) -> FeedItem {
        FeedItem(id: RecordID(unchecked: Data(repeating: 1, count: RecordID.length)), author: friend.identity,
                 scope: FeedUITestKit.friends(friend.identity), text: "Lunch?", sortTime: 10,
                 comments: comments, reactions: myReaction.map { [$0: 1] } ?? [:], myReaction: myReaction)
    }

    func myPost() -> FeedItem {
        FeedItem(id: RecordID(unchecked: Data(repeating: 2, count: RecordID.length)), author: me,
                 scope: .publicLog(me), text: "Mine", sortTime: 10)
    }

    @Test func aCommentIsPublishedInThePostsScope() async throws {
        let item = friendsPost()
        let store = makeStore(PostDetailFeature.State(me: me, item: item))
        await store.send(.binding(.set(\.commentDraft, "  Count me in  "))) {
            $0.commentDraft = "  Count me in  "
        }
        await store.send(.commentSubmitted) {
            $0.commentDraft = ""
        }
        let envelope = try #require(await receivePublish(store))
        let record = try #require(envelope.decode(CommentBody.self))
        #expect(envelope.kind == .comment)
        #expect(envelope.scope == item.scope)
        #expect(envelope.scope != FeedUITestKit.friends(me))
        #expect(record.body.post == item.id)
        #expect(record.body.text == "Count me in")
        #expect(envelope.issuedAt == FeedUITestKit.nowMillis)
    }

    @Test(arguments: ["", "   ", String(repeating: "c", count: 1_001)])
    func anInvalidCommentIsRefused(raw: String) async {
        let store = makeStore(PostDetailFeature.State(me: me, item: friendsPost(), commentDraft: raw))
        await store.send(.commentSubmitted) {
            $0.error = PostDetailFeature.invalidCommentMessage
        }
    }

    @Test func aReactionIsPublishedInThePostsScope() async throws {
        let item = friendsPost()
        let store = makeStore(PostDetailFeature.State(me: me, item: item))
        await store.send(.reactionTapped("❤️"))
        let envelope = try #require(await receivePublish(store))
        let record = try #require(envelope.decode(ReactionBody.self))
        #expect(envelope.kind == .reaction)
        #expect(envelope.scope == item.scope)
        #expect(record.body == ReactionBody(target: item.id, emoji: "❤️"))
    }

    @Test func choosingMyCurrentReactionAgainPublishesAnEmptyEmoji() async throws {
        let item = friendsPost(myReaction: "👍")
        let store = makeStore(PostDetailFeature.State(me: me, item: item))
        await store.send(.reactionTapped("👍"))
        let envelope = try #require(await receivePublish(store))
        #expect(envelope.kind == .reaction)
        #expect(envelope.scope == item.scope)
        #expect(envelope.decode(ReactionBody.self)?.body == ReactionBody(target: item.id, emoji: ""))
    }

    @Test func switchingReactionPublishesTheNewOne() async throws {
        let item = friendsPost(myReaction: "👍")
        let store = makeStore(PostDetailFeature.State(me: me, item: item))
        await store.send(.reactionTapped("😂"))
        let envelope = try #require(await receivePublish(store))
        #expect(envelope.decode(ReactionBody.self)?.body.emoji == "😂")
    }

    @Test(arguments: ["🦄", "🇯🇵", "👍🏽", "👨‍👩‍👧", "1\u{FE0F}\u{20E3}"])
    func anyValidEmojiIsPublished(_ emoji: String) async throws {
        let item = friendsPost(myReaction: "👍")
        let store = makeStore(PostDetailFeature.State(me: me, item: item))
        await store.send(.reactionTapped(emoji))
        let envelope = try #require(await receivePublish(store))
        #expect(envelope.scope == item.scope)
        #expect(envelope.decode(ReactionBody.self)?.body == ReactionBody(target: item.id, emoji: emoji))
    }

    @Test func choosingMyCurrentEmojiOutsideTheFiveAgainRemovesIt() async throws {
        let item = friendsPost(myReaction: "🦄")
        let store = makeStore(PostDetailFeature.State(me: me, item: item))
        await store.send(.reactionTapped("🦄"))
        let envelope = try #require(await receivePublish(store))
        #expect(envelope.decode(ReactionBody.self)?.body == ReactionBody(target: item.id, emoji: ""))
    }

    /// Exhaustive store: nothing is published and nothing changes.
    @Test(arguments: ["", "lol", "👍👍", "1", String(repeating: "🎉", count: 100)])
    func anInvalidReactionIsNotPublished(_ string: String) async {
        let store = makeStore(PostDetailFeature.State(me: me, item: friendsPost(myReaction: "👍")))
        await store.send(.reactionTapped(string))
    }

    @Test func focusCommentIsBindable() async {
        #expect(PostDetailFeature.State(me: me, item: friendsPost()).focusComment == false)
        let store = makeStore(PostDetailFeature.State(me: me, item: friendsPost(), focusComment: true))
        await store.send(.binding(.set(\.focusComment, false))) {
            $0.focusComment = false
        }
        await store.send(.binding(.set(\.focusComment, true))) {
            $0.focusComment = true
        }
    }

    @Test func deletingMyPostAsksThenPublishesARetractInItsScope() async throws {
        let item = myPost()
        let store = makeStore(PostDetailFeature.State(me: me, item: item))
        await store.send(.deleteTapped(item.id)) {
            $0.confirmDelete = ConfirmationDialogState {
                TextState("Delete this post?")
            } actions: {
                ButtonState(role: .destructive, action: .delete(item.id)) { TextState("Delete") }
                ButtonState(role: .cancel) { TextState("Cancel") }
            } message: {
                TextState("It will be removed for everyone who can see it.")
            }
        }
        await store.send(.confirmDelete(.presented(.delete(item.id)))) {
            $0.confirmDelete = nil
        }
        let envelope = try #require(await receivePublish(store))
        #expect(envelope.kind == .retract)
        #expect(envelope.scope == item.scope)
        #expect(envelope.decode(RetractBody.self)?.body.target == item.id)
    }

    @Test func cancellingTheDeletePublishesNothing() async {
        let item = myPost()
        let store = makeStore(PostDetailFeature.State(me: me, item: item))
        await store.send(.deleteTapped(item.id)) {
            $0.confirmDelete = ConfirmationDialogState {
                TextState("Delete this post?")
            } actions: {
                ButtonState(role: .destructive, action: .delete(item.id)) { TextState("Delete") }
                ButtonState(role: .cancel) { TextState("Cancel") }
            } message: {
                TextState("It will be removed for everyone who can see it.")
            }
        }
        await store.send(.confirmDelete(.dismiss)) {
            $0.confirmDelete = nil
        }
    }

    @Test func deletingMyCommentOnAFriendsPostRetractsInThePostsScope() async throws {
        let mine = FeedComment(id: RecordID(unchecked: Data(repeating: 5, count: RecordID.length)),
                               author: me, text: "oops", time: 11)
        let item = friendsPost(comments: [mine])
        let store = makeStore(PostDetailFeature.State(me: me, item: item))
        await store.send(.deleteTapped(mine.id)) {
            $0.confirmDelete = ConfirmationDialogState {
                TextState("Delete this comment?")
            } actions: {
                ButtonState(role: .destructive, action: .delete(mine.id)) { TextState("Delete") }
                ButtonState(role: .cancel) { TextState("Cancel") }
            } message: {
                TextState("It will be removed for everyone who can see this post.")
            }
        }
        await store.send(.confirmDelete(.presented(.delete(mine.id)))) {
            $0.confirmDelete = nil
        }
        let envelope = try #require(await receivePublish(store))
        #expect(envelope.kind == .retract)
        #expect(envelope.scope == item.scope)
        #expect(envelope.decode(RetractBody.self)?.body.target == mine.id)
    }

    @Test func iCannotDeleteSomeoneElsesPostOrComment() async {
        let theirs = FeedComment(id: RecordID(unchecked: Data(repeating: 6, count: RecordID.length)),
                                 author: friend.identity, text: "hi", time: 11)
        let item = friendsPost(comments: [theirs])
        let store = makeStore(PostDetailFeature.State(me: me, item: item))
        await store.send(.deleteTapped(item.id))
        await store.send(.deleteTapped(theirs.id))
    }

    @Test func tappingACommentAuthorOpensTheirProfile() async {
        let store = makeStore(PostDetailFeature.State(me: me, item: friendsPost()))
        let commenter = Signer.ephemeral().identity
        await store.send(.authorTapped(commenter))
        await store.receive(\.delegate.openProfile, commenter)
    }

    // MARK: - Photos (plan 11, task 4)

    func photoPost() -> FeedItem {
        var item = friendsPost()
        item.media = [FeedUITestKit.encoded(1).item, FeedUITestKit.encoded(2).item]
        return item
    }

    @Test func theOpenPhotoPostReportsItselfVisible() async {
        let item = photoPost()
        let store = makeStore(PostDetailFeature.State(me: me, item: item))
        await store.send(.postsVisible([item.id]))
        await store.receive(\.delegate.postsVisible, [item.id])
    }

    @Test func aTextPostReportsNothingVisible() async {
        let item = friendsPost()
        let store = makeStore(PostDetailFeature.State(me: me, item: item))
        await store.send(.postsVisible([item.id]))
        // Exhaustive store: a delegate would fail the test here.
    }

    @Test func tappingAPhotoAsksForTheViewerAtThatPhoto() async {
        let item = photoPost()
        let store = makeStore(PostDetailFeature.State(me: me, item: item))
        await store.send(.photoTapped(item.id, index: 1))
        await store.receive({ action in
            guard case let .delegate(.openPhoto(post, index)) = action else { return false }
            return post == item.id && index == 1
        })
        // No such photo, or another post: nothing opens.
        await store.send(.photoTapped(item.id, index: 2))
        await store.send(.photoTapped(myPost().id, index: 0))
    }

    @Test func theAudienceBadgeNamesTheAudience() {
        let group = CircleID(unchecked: Data(repeating: 4, count: CircleID.length))
        #expect(PostDetailFeature.State(me: me, item: friendsPost()).audienceLabel == "Friends")
        #expect(PostDetailFeature.State(me: me, item: myPost()).audienceLabel == "Public")
        var inGroup = myPost()
        inGroup.scope = .circle(group)
        #expect(PostDetailFeature.State(me: me, item: inGroup, circleNames: [group: "Hikers"]).audienceLabel == "Hikers")
    }
}

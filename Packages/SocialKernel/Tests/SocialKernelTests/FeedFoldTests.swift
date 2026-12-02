import Foundation
import Testing
@testable import SocialKernel

@Suite struct FeedFoldTests {
    let me = Signer.ephemeral()
    let ada = Signer.ephemeral()
    let bob = Signer.ephemeral()
    let stranger = Signer.ephemeral()

    var adaFriends: Scope { .circle(FriendsCircle.id(of: ada.identity)) }
    var hiddenCircle: Scope { .circle(FriendsCircle.id(of: stranger.identity)) }

    func env<Body: Codable & Equatable & Sendable>(
        _ signer: Signer, _ kind: RecordKind, _ body: Body, _ scope: Scope, at: UInt64
    ) throws -> RecordEnvelope {
        try #require(RecordEnvelope(signer.sign(body, kind: kind, scope: scope, issuedAt: at)))
    }

    func post(_ signer: Signer, _ text: String, at: UInt64, scope: Scope? = nil) throws -> RecordEnvelope {
        try env(signer, .post, PostBody(text: text), scope ?? adaFriends, at: at)
    }

    func comment(_ signer: Signer, on post: RecordEnvelope, _ text: String, at: UInt64, scope: Scope? = nil) throws -> RecordEnvelope {
        try env(signer, .comment, CommentBody(post: post.id, text: text), scope ?? post.scope, at: at)
    }

    func react(_ signer: Signer, to post: RecordEnvelope, _ emoji: String, at: UInt64, scope: Scope? = nil) throws -> RecordEnvelope {
        try env(signer, .reaction, ReactionBody(target: post.id, emoji: emoji), scope ?? post.scope, at: at)
    }

    func retract(_ signer: Signer, _ target: RecordEnvelope, at: UInt64, scope: Scope? = nil) throws -> RecordEnvelope {
        try env(signer, .retract, RetractBody(target: target.id), scope ?? target.scope, at: at)
    }

    /// Everything received at its own issuedAt unless given.
    func fold(_ records: [RecordEnvelope], received: [RecordID: UInt64] = [:],
              canRead: (Scope) -> Bool = { _ in true }) -> [FeedItem] {
        FeedFold.items(
            me: me.identity,
            records: records.map { ($0, receivedAt: received[$0.id] ?? $0.issuedAt) },
            canRead: canRead)
    }

    /// The first item, failing the test (rather than trapping) when there is none.
    func first(_ items: [FeedItem]) throws -> FeedItem {
        try #require(items.first)
    }

    @Test func futureDatedPostIsClampedToItsReceiptTime() throws {
        let old = try post(ada, "old", at: 1_000)
        let liar = try post(bob, "from the future", at: 86_400_000 + 5_000)   // clock a day ahead
        let recent = try post(ada, "recent", at: 3_000)
        let items = fold([old, liar, recent], received: [liar.id: 2_000])
        #expect(items.map(\.text) == ["recent", "from the future", "old"])
        #expect(items.map(\.sortTime) == [3_000, 2_000, 1_000])
    }

    @Test func sameTimeIsOrderedByRecordID() throws {
        let one = try post(ada, "one", at: 10)
        let two = try post(bob, "two", at: 10)
        let expected = [one, two].sorted { $0.id > $1.id }.map(\.id)
        #expect(fold([one, two]).map(\.id) == expected)
        #expect(fold([two, one]).map(\.id) == expected)
    }

    /// Bob's comment reaches me (received at 8) before Ada's post (received at 10, Ada's clock
    /// slightly behind his).
    @Test func commentArrivingBeforeItsPostAttachesOnceThePostArrives() throws {
        let p = try post(ada, "hello", at: 10)
        let c = try comment(bob, on: p, "first!", at: 8)
        #expect(fold([c]).isEmpty)
        let items = fold([c, p])
        #expect(items.count == 1)
        #expect(try first(items).comments == [FeedComment(id: c.id, author: bob.identity, text: "first!", time: 8)])
    }

    @Test func commentsAreOldestFirstAndOnlyInThePostsScope() throws {
        let p = try post(ada, "hello", at: 10)
        let later = try comment(bob, on: p, "later", at: 30)
        let earlier = try comment(me, on: p, "earlier", at: 20)
        let elsewhere = try comment(bob, on: p, "wrong audience", at: 25, scope: .publicLog(bob.identity))
        let items = fold([later, p, elsewhere, earlier])
        #expect(try first(items).comments.map(\.text) == ["earlier", "later"])
    }

    @Test func reactionsReplaceAndRemove() throws {
        let p = try post(ada, "hello", at: 10)
        let bobLike = try react(bob, to: p, "👍", at: 11)
        let bobHeart = try react(bob, to: p, "❤️", at: 12)
        let mine = try react(me, to: p, "❤️", at: 13)
        var items = fold([bobHeart, bobLike, p, mine])
        #expect(try first(items).reactions == ["❤️": 2])
        #expect(try first(items).myReaction == "❤️")

        let bobRemoves = try react(bob, to: p, "", at: 14)
        let myLaugh = try react(me, to: p, "😂", at: 15)
        items = fold([bobHeart, bobLike, p, mine, bobRemoves, myLaugh])
        #expect(try first(items).reactions == ["😂": 1])
        #expect(try first(items).myReaction == "😂")

        let myRemoval = try react(me, to: p, "", at: 16)
        items = fold([bobHeart, bobLike, p, mine, bobRemoves, myLaugh, myRemoval])
        #expect(try first(items).reactions == [:])
        #expect(try first(items).myReaction == nil)
    }

    @Test func reactionInAnotherScopeIsIgnored() throws {
        let p = try post(ada, "hello", at: 10)
        let stray = try react(bob, to: p, "👍", at: 11, scope: .publicLog(bob.identity))
        #expect(try first(fold([p, stray])).reactions == [:])
    }

    @Test func retractByAuthorRemovesPostAndComments() throws {
        let p = try post(ada, "oops", at: 10)
        let keep = try post(ada, "keep", at: 5)
        let c = try comment(bob, on: p, "ha", at: 11)
        let r = try retract(ada, p, at: 12)
        let items = fold([p, keep, c, r])
        #expect(items.map(\.text) == ["keep"])
        // A retract arriving before its target still removes it.
        #expect(fold([r, c, p]).isEmpty)
    }

    @Test func retractByAnotherPersonIsIgnored() throws {
        let p = try post(ada, "mine", at: 10)
        let c = try comment(bob, on: p, "ha", at: 11)
        let byBob = try retract(bob, p, at: 12)
        let byAdaOfBobsComment = try retract(ada, c, at: 13)
        let items = fold([p, c, byBob, byAdaOfBobsComment])
        #expect(items.map(\.text) == ["mine"])
        #expect(try first(items).comments.map(\.text) == ["ha"])
    }

    @Test func retractInAnotherScopeIsIgnored() throws {
        let p = try post(ada, "mine", at: 10)
        let r = try retract(ada, p, at: 12, scope: .publicLog(ada.identity))
        #expect(fold([p, r]).map(\.text) == ["mine"])
    }

    @Test func retractOfACommentRemovesOnlyThatComment() throws {
        let p = try post(ada, "post", at: 10)
        let c1 = try comment(bob, on: p, "keep", at: 11)
        let c2 = try comment(bob, on: p, "drop", at: 12)
        let r = try retract(bob, c2, at: 13)
        let items = fold([p, c1, c2, r])
        #expect(try first(items).comments.map(\.text) == ["keep"])
    }

    @Test func postInAScopeICannotReadIsExcluded() throws {
        let visible = try post(ada, "friends only", at: 10)
        let hidden = try post(stranger, "not for me", at: 20, scope: hiddenCircle)
        let hiddenComment = try comment(stranger, on: visible, "sneaky", at: 21, scope: hiddenCircle)
        let canRead: (Scope) -> Bool = { $0 != hiddenCircle }
        let items = fold([visible, hidden, hiddenComment], canRead: canRead)
        #expect(items.map(\.text) == ["friends only"])
        #expect(try first(items).comments.isEmpty)
    }

    @Test func recordWhoseBodyDoesNotMatchItsKindIsIgnored() throws {
        let p = try post(ada, "real", at: 10)
        let fake = try env(bob, .post, CommentBody(post: p.id, text: "not a post"), adaFriends, at: 11)
        #expect(fold([p, fake]).map(\.text) == ["real"])
    }

    @Test func duplicateRecordCountsOnceWithItsEarliestReceipt() throws {
        let p = try post(ada, "hi", at: 5_000)
        let items = FeedFold.items(
            me: me.identity,
            records: [(p, receivedAt: 4_000), (p, receivedAt: 3_000), (p, receivedAt: 9_000)],
            canRead: { _ in true })
        #expect(items.count == 1)
        #expect(try first(items).sortTime == 3_000)
    }

    @Test func timelineFiltersByAuthorAndKeepsOrder() throws {
        let a1 = try post(ada, "a1", at: 10)
        let b1 = try post(bob, "b1", at: 20)
        let a2 = try post(ada, "a2", at: 30)
        let items = fold([a1, b1, a2])
        #expect(FeedFold.timeline(of: ada.identity, in: items).map(\.text) == ["a2", "a1"])
        #expect(FeedFold.timeline(of: bob.identity, in: items).map(\.text) == ["b1"])
        #expect(FeedFold.timeline(of: me.identity, in: items).isEmpty)
    }

    @Test func textLimits() {
        #expect(PostBody.validText("  hi  ") == "hi")
        #expect(PostBody.validText("   ") == nil)
        #expect(PostBody.validText(String(repeating: "a", count: 5_000)) != nil)
        #expect(PostBody.validText(String(repeating: "a", count: 5_001)) == nil)
        #expect(CommentBody.validText(String(repeating: "a", count: 1_000)) != nil)
        #expect(CommentBody.validText(String(repeating: "a", count: 1_001)) == nil)
        #expect(CommentBody.validText("") == nil)
    }
}

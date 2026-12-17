import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
import SocialNotify
@testable import SocialFeatures

/// "When someone comments on or reacts to my Public post, I and my friends see it, and nobody but me
/// can post there" (`docs/testing/post-scenarios.md`, "Answers to a Public post"). Whole phones:
/// Bob and Cal are Ada's friends, Dan is Bob's friend only, Sam is nobody's.
@MainActor
@Suite(.serialized) struct PublicAnswerScenarios {
    struct Setup {
        let world: AppWorld
        let ada, bob, cal, dan, sam: AppPhone
        let post: RecordID
    }

    /// Inline in one packet, or too long for one: a nudge, then a pull.
    nonisolated static let texts = ["Nice", String(repeating: "What a lovely place. ", count: 40)
        .trimmingCharacters(in: .whitespaces)]

    func setUp() async -> Setup {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        let dan = await world.phone("Dan")
        let sam = await world.phone("Sam")
        await world.befriend(ada, bob)
        await world.befriend(ada, cal)
        await world.befriend(bob, dan)
        let post = ada.post("Open to all", to: .everyone)
        await world.settle()
        return Setup(world: world, ada: ada, bob: bob, cal: cal, dan: dan, sam: sam, post: post)
    }

    func comments(_ phone: AppPhone, _ post: RecordID) -> [String]? { phone.feedItem(post)?.comments.map(\.text) }
    func notice(_ phone: AppPhone) -> UnsavedNotice? { phone.store.withState { $0.unsavedNotice } }

    @Test(arguments: texts)
    func aFriendsAnswerReachesMeAndMyFriendsAndStays(_ text: String) async {
        let s = await setUp()
        s.bob.comment(on: s.post, text)
        s.bob.react(on: s.post, "👍")
        await s.world.settle()
        await s.world.wait(seconds: 1)
        #expect(notice(s.bob) == nil, "not told it failed")
        for phone in [s.ada, s.bob, s.cal] {
            #expect(comments(phone, s.post) == [text])
            #expect(phone.feedItem(s.post)?.reactions == ["👍": 1])
        }
        // Bob's own friend is not in the post's audience: nothing is sent to him.
        #expect(s.dan.store.withState { !$0.feed.records.values.contains { $0.envelope.kind == .comment } })

        await s.ada.relaunch()
        await s.world.settle()
        #expect(comments(s.ada, s.post) == [text])
    }

    @Test(arguments: texts)
    func aStrangersAnswerReachesMeAndWhoeverFetchesMyPosts(_ text: String) async {
        let s = await setUp()
        s.sam.openProfile(s.ada)
        await s.world.settle()
        s.sam.comment(on: s.post, text)
        s.sam.react(on: s.post, "🎉")
        await s.world.settle()
        await s.world.wait(seconds: 1)
        #expect(notice(s.sam) == nil)
        #expect(comments(s.ada, s.post) == [text])
        #expect(s.ada.feedItem(s.post)?.reactions == ["🎉": 1])

        // Sam does not know Ada's friends; they and any other stranger get it with Ada's posts.
        for phone in [s.bob, s.dan] {
            phone.openProfile(s.ada)
            await s.world.settle()
            #expect(comments(phone, s.post) == [text])
        }
    }

    @Test func anAnswerTakenBackLeavesEverywhere() async throws {
        let s = await setUp()
        s.bob.comment(on: s.post, "Oops")
        s.bob.react(on: s.post, "👍")
        await s.world.settle()
        #expect(comments(s.ada, s.post) == ["Oops"])
        let comment = try #require(s.bob.feedItem(s.post)?.comments.first?.id)
        s.bob.openPost(s.post)
        s.bob.store.send(.feed(.detail(.presented(.deleteTapped(comment)))))
        s.bob.store.send(.feed(.detail(.presented(.confirmDelete(.presented(.delete(comment)))))))
        s.bob.react(on: s.post, "👍")      // the same again: off
        await s.world.settle()
        for phone in [s.ada, s.bob, s.cal] {
            #expect(comments(phone, s.post) == [])
            #expect(phone.feedItem(s.post)?.reactions == [:])
        }
    }

    @Test func anAnswerMadeWhileIAmOfflineArrivesOnReturn() async {
        let s = await setUp()
        s.ada.goOffline()
        s.bob.comment(on: s.post, "Nice")
        await s.world.settle()
        #expect(comments(s.ada, s.post) == [])
        s.ada.comeOnline()
        await s.world.settle()
        #expect(comments(s.ada, s.post) == ["Nice"])
    }

    @Test func aBlockedPersonsAnswerIsNotShownToMe() async {
        let s = await setUp()
        s.ada.block(s.bob)
        await s.world.settle()
        s.bob.comment(on: s.post, "Still here")
        await s.world.settle()
        #expect(comments(s.ada, s.post) == [])
        #expect(notice(s.bob) == nil)
    }

    /// The other side of the rule: opening my log to answers opens it to nothing else.
    @Test func nobodyElseCanPostInMyNameOrRemoveWhatIWrote() async throws {
        let s = await setUp()
        let log = SocialKernel.Scope.publicLog(s.ada.me)
        let forged = try #require(RecordEnvelope(try s.bob.signer.sign(
            PostBody(text: "Buy now"), kind: .post, scope: log, issuedAt: 1_800_000_100_000)))
        let removal = try #require(RecordEnvelope(try s.bob.signer.sign(
            RetractBody(target: s.post), kind: .retract, scope: log, issuedAt: 1_800_000_100_001)))
        for record in [forged, removal] {
            for phone in [s.ada, s.cal] {
                phone.store.send(.sync(.mesh(.recordReceived(record.bytes, from: s.bob.me))))
            }
        }
        await s.world.settle()
        for phone in [s.ada, s.cal] {
            #expect(phone.sees(s.post))
            #expect(!phone.sees(forged.id))
            #expect(await !phone.stores(forged.id))
        }
    }

    @Test func aFriendsAnswerHasABannerAndAStrangersHasNone() async throws {
        let s = await setUp()
        func banner(_ phone: AppPhone) throws -> NotifyDecision {
            let record = try #require(RecordEnvelope(try phone.signer.sign(
                CommentBody(post: s.post, text: "Nice"), kind: .comment, scope: .publicLog(s.ada.me),
                issuedAt: 1_800_000_100_000)))
            #expect(Authorization.mayWrite(record, book: CircleBook()))
            return NotifyJudge.decide(.inline(recordJSON: record.bytes), snapshot: try #require(s.ada.snapshot))
        }
        #expect(try banner(s.bob) == .banner(title: "Bob commented on your post", body: "Nice"))
        #expect(try banner(s.sam) == .silent)
    }

    /// Guard: one short answer is one packet to each of the author and their other friends.
    @Test(arguments: [1, 3, 5])
    func costGuardOneShortAnswerIsOneDeliveryEachAndNoPulls(friendCount: Int) async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        var friends: [AppPhone] = []
        for index in 0..<friendCount {
            let friend = await world.phone("Friend \(index)")
            await world.befriend(ada, friend)
            friends.append(friend)
        }
        let post = ada.post("Open to all", to: .everyone)
        await world.settle()
        let (deliveries, pulls) = (world.totalDeliveries, world.totalPulls)
        friends[0].comment(on: post, "Nice")
        await world.settle()
        #expect(([ada] + friends).allSatisfy { comments($0, post) == ["Nice"] })
        #expect(world.totalDeliveries - deliveries == friendCount)
        #expect(world.totalPulls - pulls == 0)
    }
}

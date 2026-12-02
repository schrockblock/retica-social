import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
@testable import SocialFeatures

/// The post scenarios (`docs/testing/post-scenarios.md`): whole phones (`AppWorld`), friendships
/// made by scanning and accepting, posts made through the composer, asserting each person's feed
/// and profiles.
@MainActor
@Suite(.serialized) struct PostScenarios {
    /// Far past one packet: travels as a nudge and is pulled.
    static let longText = String(repeating: "A long walk on the hill today. ", count: 40)

    @Test func aFriendsPostIsSeenByAFriendOnly() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")      // Bob's friend, not Ada's
        let sam = await world.phone("Sam")      // nobody's friend
        await world.befriend(ada, bob)
        await world.befriend(bob, cal)

        let post = ada.post("Dinner at mine on Friday")
        await world.settle()
        #expect(ada.sees(post))
        #expect(bob.sees(post))
        #expect(!cal.sees(post))
        #expect(!sam.sees(post))
        #expect(bob.feedItem(post)?.author == ada.me)
    }

    @Test func aPublicPostIsSeenByAFriendAtOnceAndByAStrangerAfterOpeningTheProfile() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")      // Bob's friend, not Ada's
        await world.befriend(ada, bob)
        await world.befriend(bob, cal)

        let post = ada.post("The bakery reopened", to: .everyone)
        await world.settle()
        #expect(bob.sees(post))
        #expect(!cal.sees(post))

        // Cal: Friends > Bob > Ada (in Bob's friends list). Ada's profile opens and pulls her
        // public log.
        cal.openProfileOnFriendsTab(bob.me)
        cal.tapFriendInOpenProfile(ada.me)
        await world.settle()
        #expect(cal.friendsTabProfile?.person == ada.me)
        #expect(cal.friendsTabProfile?.timeline.map(\.id) == [post])
        #expect(cal.friendsTabProfile?.displayName == "Ada")
    }

    @Test func aFriendsCommentIsSeenByMyOtherFriendsOnly() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")      // Ada's friend
        let dan = await world.phone("Dan")      // Bob's friend, not Ada's
        await world.befriend(ada, bob)
        await world.befriend(ada, cal)
        await world.befriend(bob, dan)

        let post = ada.post("Who's coming to the quiz?")
        await world.settle()
        bob.comment(on: post, "Me!")
        await world.settle()

        #expect(bob.feedItem(post)?.comments.map(\.text) == ["Me!"])
        withKnownIssue("A friend's comment in my Friends circle is refused: Authorization.mayWrite lets only the owner write to a .friends circle (Authorization.swift, case .friends), so SyncFeature.publish drops it and every receiver would refuse it") {
            #expect(ada.feedItem(post)?.comments.map(\.text) == ["Me!"])
            #expect(cal.feedItem(post)?.comments.map(\.text) == ["Me!"])
            #expect(cal.feedItem(post)?.comments.first?.author == bob.me)
        }
        #expect(!dan.sees(post))
        #expect(dan.store.withState { !$0.feed.records.values.contains { $0.envelope.kind == .comment } })
    }

    @Test func aReactionIsSeenByTheSameAudience() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        let dan = await world.phone("Dan")      // Bob's friend, not Ada's
        await world.befriend(ada, bob)
        await world.befriend(ada, cal)
        await world.befriend(bob, dan)

        let post = ada.post("New bike!")
        await world.settle()
        ada.react(on: post, "❤️")
        bob.react(on: post, "👍")
        await world.settle()

        #expect(ada.feedItem(post)?.myReaction == "❤️")
        #expect(cal.feedItem(post)?.reactions["❤️"] == 1)
        withKnownIssue("A friend's reaction in my Friends circle is refused: Authorization.mayWrite lets only the owner write to a .friends circle (Authorization.swift, case .friends)") {
            #expect(ada.feedItem(post)?.reactions["👍"] == 1)
            #expect(cal.feedItem(post)?.reactions["👍"] == 1)
        }
        #expect(!dan.sees(post))
    }

    @Test func aRetractRemovesThePostForEveryoneWhoHadIt() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        await world.befriend(ada, bob)
        await world.befriend(ada, cal)

        let keep = ada.post("This one stays")
        let gone = ada.post("Oops, wrong audience")
        await world.settle()
        #expect(bob.sees(gone) && cal.sees(gone))

        ada.delete(gone)
        await world.settle()
        #expect(!ada.sees(gone))
        #expect(!bob.sees(gone))
        #expect(!cal.sees(gone))
        #expect(bob.sees(keep) && cal.sees(keep))
    }

    @Test func postsMadeWhileAFriendIsOfflineAppearOnReturnInTimeOrder() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        await world.befriend(ada, bob)
        await world.befriend(cal, bob)

        // The reader is away while Ada posts.
        bob.goOffline()
        let whileAway = ada.post("Posted while Bob was away")
        await world.settle()
        #expect(!bob.sees(whileAway))
        bob.comeOnline()
        await world.settle()
        #expect(bob.sees(whileAway))

        // The author is away: Ada writes first, Cal writes later, Ada's arrives last.
        ada.goOffline()
        await world.wait(seconds: 5)
        let older = ada.post("Written on the train")
        await world.wait(seconds: 5)
        let newer = cal.post("Written at home")
        await world.settle()
        #expect(bob.sees(newer))
        #expect(!bob.sees(older))
        ada.comeOnline()
        await world.settle()

        // Newest written first, whatever the arrival order.
        #expect(bob.feedTexts == ["Written at home", "Written on the train", "Posted while Bob was away"])
    }

    @Test func aLongPostArrivesByPull() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        await world.befriend(ada, bob)

        let pullsBefore = world.fabric.pulls(by: bob.me)
        let post = ada.post(Self.longText)
        await world.settle()
        let stored = try? await ada.recordStore.record(post)
        #expect((stored ?? nil) != nil)
        if let record = stored ?? nil {
            #expect(!world.fabric.travelsInline(record))
        }
        #expect(bob.sees(post))
        #expect(bob.feedItem(post)?.text == Self.longText.trimmingCharacters(in: .whitespacesAndNewlines))
        #expect(world.fabric.pulls(by: bob.me) > pullsBefore)
    }

    @Test func afterUnfriendingTheirFriendsPostsLeaveMyFeedAndNewOnesNeverArrive() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        await world.befriend(ada, bob)

        let before = ada.post("Before")
        let bobsBefore = bob.post("Bob before")
        await world.settle()
        #expect(bob.sees(before))
        #expect(ada.sees(bobsBefore))

        bob.unfriend(ada)
        await world.settle()
        #expect(!bob.sees(before))
        #expect(!ada.sees(bobsBefore))

        let after = ada.post("After")
        let afterLong = ada.post(Self.longText + " after")
        await world.settle()
        #expect(!bob.sees(after))
        #expect(!bob.sees(afterLong))
        #expect(await bob.stores(after) == false)
    }

    @Test(arguments: [1, 3, 5])
    func costGuardOneShortFriendsPostIsNDeliveriesAndNoPulls(friendCount: Int) async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        var friends: [AppPhone] = []
        for index in 0..<friendCount {
            let friend = await world.phone("Friend \(index)")
            await world.befriend(ada, friend)
            friends.append(friend)
        }
        await world.settle()

        let deliveries = world.totalDeliveries
        let pulls = world.totalPulls
        let post = ada.post("Short and sweet")
        await world.settle()
        #expect(friends.allSatisfy { $0.sees(post) })
        #expect(world.totalDeliveries - deliveries == friendCount)
        #expect(world.totalPulls - pulls == 0)
    }
}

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
        #expect(ada.feedItem(post)?.comments.map(\.text) == ["Me!"])
        #expect(cal.feedItem(post)?.comments.map(\.text) == ["Me!"])
        #expect(cal.feedItem(post)?.comments.first?.author == bob.me)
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
        #expect(ada.feedItem(post)?.reactions["👍"] == 1)
        #expect(cal.feedItem(post)?.reactions["👍"] == 1)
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

    /// Who I am to others when I post: the dimension a post's survival varied along (2026-12-15: a
    /// Friends post by someone with no friends yet showed until the app restarted, then was gone).
    enum Ties: CaseIterable {
        case neverHadAFriend, requestUnanswered, oneFriend, unfriendedTheOnlyOne
    }

    /// Posts my own phone shows are still there after the app restarts, whoever I know, to either
    /// built-in audience, with the comment and reaction I put on them.
    @Test(arguments: Ties.allCases, [true, false])
    func myPostIsStillThereAfterARestart(ties: Ties, toFriends: Bool) async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        switch ties {
        case .neverHadAFriend: break
        case .requestUnanswered: ada.scanCode(of: bob)
        case .oneFriend: await world.befriend(ada, bob)
        case .unfriendedTheOnlyOne:
            await world.befriend(ada, bob)
            ada.unfriend(bob)
        }
        await world.settle()

        let post = ada.post("First light on the hill", to: toFriends ? .friends : .everyone)
        ada.comment(on: post, "Cold, though")
        ada.react(on: post, "🎉")
        await world.settle()
        #expect(ada.sees(post))

        await ada.relaunch()
        await world.settle()
        #expect(await ada.stores(post))
        #expect(ada.sees(post))
        #expect(ada.feedItem(post)?.comments.map(\.text) == ["Cold, though"])
        #expect(ada.feedItem(post)?.myReaction == "🎉")
    }

    /// What I wrote to Friends before I had any reaches my first friend, as any earlier Friends post
    /// does, and never someone who is not one.
    @Test func aFriendsPostMadeBeforeMyFirstFriendReachesThemOnceWeAreFriends() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let sam = await world.phone("Sam")      // nobody's friend
        let early = ada.post("Anyone here yet?")
        await world.settle()
        #expect(!bob.sees(early))

        await ada.relaunch()
        await world.befriend(ada, bob)
        let later = ada.post("Hello Bob")
        await world.settle()
        bob.store.send(.feed(.refreshPulled))
        await world.settle()
        #expect(bob.sees(later))
        #expect(bob.sees(early))
        #expect(!sam.sees(early))
        #expect(await sam.stores(early) == false)
    }

    /// The moment I post relative to the launch load: the instant the feed is on screen, before my
    /// stored Friends list has been read. The post waits for it: it reaches my friend, is there
    /// after another restart, and no second list replaces the one that names him.
    @Test(arguments: [true, false])
    func aPostMadeAsTheAppOpensIsKeptAndReachesItsAudience(toFriends: Bool) async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        await world.befriend(ada, bob)
        let group = await world.group(owner: ada, members: [bob])
        let stored = await ada.storedCount()

        await ada.relaunch()
        let post = ada.post("Back again", to: toFriends ? .friends : .group(group))
        #expect(!ada.store.withState { $0.isBookLoaded }, "the scenario needs the post made before the load ends")
        await world.settle()
        #expect(bob.sees(post))
        #expect(ada.friends == [bob.me])
        #expect(await ada.storedCount() == stored + 1)     // the post, and no new list

        await ada.relaunch()
        await world.settle()
        #expect(ada.sees(post))
        #expect(ada.friends == [bob.me])
    }

    /// The guard on the fix: with no friends a Friends post is sent to nobody, and the Friends list
    /// it needs is written once, not once per post.
    @Test func costGuardFriendsPostsWithNoFriendsSendNothingAndWriteOneList() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        _ = await world.phone("Bob")
        await world.settle()
        let deliveries = world.totalDeliveries
        let stored = await ada.storedCount()

        ada.post("One")
        ada.post("Two")
        await world.settle()
        await ada.relaunch()
        ada.post("Three")
        await world.settle()
        #expect(world.totalDeliveries == deliveries)
        #expect(await ada.storedCount() == stored + 4)     // three posts and one Friends list
    }

    /// A friend comments on and reacts to my Public post: I should get both, and they should not be
    /// told it failed.
    @Test func aFriendsCommentAndReactionOnMyPublicPostReachMe() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        await world.befriend(ada, bob)
        let post = ada.post("Open to all", to: .everyone)
        await world.settle()
        #expect(bob.sees(post))
        bob.comment(on: post, "Nice")
        bob.react(on: post, "👍")
        await world.settle()
        await world.wait(seconds: 1)
        withKnownIssue("Only its owner may write to a public log (Authorization.mayWrite, .publicLog), so Sync refuses anyone else's comment or reaction on a Public post. The spec sends a comment to the post's audience.") {
            #expect(ada.feedItem(post)?.comments.map(\.text) == ["Nice"])
            #expect(ada.feedItem(post)?.reactions == ["👍": 1])
            #expect(bob.store.withState { $0.unsavedNotice } == nil)
        }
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

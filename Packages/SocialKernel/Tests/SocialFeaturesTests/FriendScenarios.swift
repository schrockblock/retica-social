import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
@testable import SocialFeatures

/// The friend scenarios (`docs/testing/friend-scenarios.md`): whole phones (`AppWorld`), driven as a
/// person drives them, asserting what each person sees.
@MainActor
@Suite(.serialized) struct FriendScenarios {
    @Test func requestAndAcceptMakesEachTheOthersFriend() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")

        ada.scanCode(of: bob)
        await world.settle()
        #expect(ada.sent == [bob.me])
        #expect(bob.requests == [ada.me])
        #expect(ada.friends.isEmpty)
        #expect(bob.friends.isEmpty)

        bob.acceptRequest(from: ada)
        await world.settle()
        #expect(ada.friends == [bob.me])
        #expect(bob.friends == [ada.me])
        #expect(ada.sent.isEmpty)
        #expect(bob.requests.isEmpty)
    }

    @Test func crossedRequestsEndAsFriends() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")

        // Both off the air, each scans the other: neither has seen the other's request.
        ada.goOffline()
        bob.goOffline()
        ada.scanCode(of: bob)
        bob.scanCode(of: ada)
        await world.settle()
        #expect(ada.sent == [bob.me])
        #expect(bob.sent == [ada.me])

        ada.comeOnline()
        bob.comeOnline()
        await world.settle()
        #expect(ada.friends == [bob.me])
        #expect(bob.friends == [ada.me])
        #expect(ada.sent.isEmpty && ada.requests.isEmpty)
        #expect(bob.sent.isEmpty && bob.requests.isEmpty)
    }

    @Test func aRequestToAnOfflinePersonAppearsWhenTheyReturn() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")

        bob.goOffline()
        ada.scanCode(of: bob)
        await world.settle()
        #expect(ada.sent == [bob.me])
        #expect(bob.requests.isEmpty)

        bob.comeOnline()
        await world.settle()
        #expect(bob.requests == [ada.me])

        bob.acceptRequest(from: ada)
        await world.settle()
        #expect(ada.friends == [bob.me])
        #expect(bob.friends == [ada.me])
    }

    @Test func anAcceptMadeWhileTheRequesterIsOfflineArrivesOnReturn() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")

        ada.scanCode(of: bob)
        await world.settle()
        ada.goOffline()
        bob.acceptRequest(from: ada)
        await world.settle()
        #expect(bob.friends == [ada.me])
        #expect(ada.friends.isEmpty)
        #expect(ada.sent == [bob.me])

        ada.comeOnline()
        await world.settle()
        #expect(ada.friends == [bob.me])
        #expect(ada.sent.isEmpty)
    }

    @Test func afterFriendshipEachSeesTheOthersFriendsList() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")

        // Before: no list.
        #expect(ada.friendsListOnProfile(of: bob) == nil)

        await world.befriend(ada, bob)
        await world.befriend(bob, cal)

        // Ada sees Bob's friends (herself and Cal); Bob sees Ada's (himself).
        #expect(Set(ada.friendsListOnProfile(of: bob) ?? []) == [ada.me, cal.me])
        #expect(bob.friendsListOnProfile(of: ada) == [bob.me])
        // Cal is Bob's friend, not Ada's: Ada's list stays hidden from him.
        #expect(cal.friendsListOnProfile(of: ada) == nil)
    }

    @Test func unfriendEndsItForBothAndTheRemovedPersonIsRefused() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        await world.befriend(ada, bob)
        await world.befriend(ada, cal)
        #expect(Set(bob.friendsListOnProfile(of: ada) ?? []) == [bob.me, cal.me])

        ada.unfriend(bob)
        await world.settle()
        #expect(ada.friends == [cal.me])
        #expect(bob.friends.isEmpty)

        // Neither sees the other's friends list any more.
        withKnownIssue("A removed friend still receives the owner's new Friends roster (Recipients.of sends a roster to the members it removes) and FriendsFeature.State.friendsList(of:) shows any roster held, without checking that I am in it (FriendsFeature.swift friendsList)") {
            #expect(bob.friendsListOnProfile(of: ada) == nil)
            #expect(ada.friendsListOnProfile(of: bob) == nil)
        }

        // Ada posts to Friends something only a pull can carry; Bob asks Ada for her Friends
        // circle and gets nothing.
        let long = ada.post(String(repeating: "after the unfriend ", count: 70))
        await world.settle()
        bob.store.send(.sync(.pullScope(.circle(FriendsCircle.id(of: ada.me)), from: ada.me)))
        await world.settle()
        #expect(await bob.stores(long) == false)
        #expect(!bob.sees(long))
        #expect(cal.sees(long))
    }

    @Test func aStrangerNeverSeesAFriendsRoster() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let stranger = await world.phone("Sam")
        await world.befriend(ada, bob)

        // Sam opens Ada's profile (from a name in a feed or comment) and asks for her Friends circle.
        stranger.store.send(.openProfile(ada.me))
        stranger.store.send(.sync(.pullScope(.circle(FriendsCircle.id(of: ada.me)), from: ada.me)))
        await world.settle()
        #expect(stranger.store.withState { $0.profile?.friends } == nil)
        #expect(stranger.store.withState { $0.friends.friendsList(of: ada.me) } == nil)
        let rosters = (try? await stranger.recordStore.records(.circle(FriendsCircle.id(of: ada.me)))) ?? []
        #expect(rosters.isEmpty)
    }

    @Test func aThirdPersonInAFriendsListCanBeSentARequest() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        await world.befriend(ada, bob)
        await world.befriend(bob, cal)

        // Ada: Friends > Bob > Cal (in Bob's friends list) > Add Friend.
        ada.openProfileOnFriendsTab(bob.me)
        ada.tapFriendInOpenProfile(cal.me)
        #expect(ada.friendsTabProfile?.person == cal.me)
        #expect(ada.friendsTabProfile?.primaryButton == .addFriend)
        ada.tapAddFriendInOpenProfile()
        await world.settle()
        #expect(ada.friendsTabProfile?.primaryButton == .requested)
        #expect(ada.sent == [cal.me])
        #expect(cal.requests == [ada.me])

        cal.acceptRequest(from: ada)
        await world.settle()
        #expect(ada.friends.contains(cal.me))
        #expect(cal.friends.contains(ada.me))
    }
}

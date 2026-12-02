import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
@testable import SocialFeatures

/// The group scenarios (`docs/testing/group-scenarios.md`): whole phones (`AppWorld`), friendships
/// made by scanning and accepting, groups made, joined, posted to and left through the Groups tab,
/// asserting each person's feed, Groups tab and group page.
@MainActor
@Suite(.serialized) struct GroupScenarios {
    static let longText = PostScenarios.longText

    // MARK: - Who sees a group post

    @Test func aMemberSeesAGroupPostWithTheGroupsBadgeAndANonMemberDoesNot() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        let dan = await world.phone("Dan")      // Ada's friend, not in the group
        await world.befriend(ada, dan)
        let group = await world.group(owner: ada, members: [bob, cal])

        #expect(ada.audienceChoices == ["Public", "Friends", "Hill Street"])
        #expect(bob.audienceChoices == ["Public", "Friends", "Hill Street"])
        #expect(!dan.audienceChoices.contains("Hill Street"))

        let short = ada.post("Street party on Saturday", to: .group(group))
        let long = ada.post(Self.longText, to: .group(group))
        await world.settle()
        for member in [bob, cal] {
            #expect(member.sees(short))
            #expect(member.sees(long))
            #expect(member.badge(short) == "Hill Street")
            // Both on the group page too (posted in the same instant, so in either order).
            #expect(Set(member.groupPageTexts(group))
                    == ["Street party on Saturday", Self.longText.trimmingCharacters(in: .whitespacesAndNewlines)])
        }
        #expect(!dan.sees(short))
        #expect(await dan.stores(short) == false)
        #expect(await dan.stores(long) == false)
    }

    @Test func aMemberAddedLaterSeesLaterPostsAtOnceAndEarlierOnesAfterAPullFromAnyMember() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        let group = await world.group(owner: ada, members: [bob])
        await world.befriend(ada, cal)

        let earlier = ada.post("Before Cal joined", to: .group(group))
        await world.wait(seconds: 1)
        let bobsEarlier = bob.post("Bob, before Cal joined", to: .group(group))
        await world.settle()

        // The roster adding Cal is too large for one packet: Cal is nudged, pulls the group from
        // Ada, and gets the roster and everything earlier in that one pull.
        ada.addToGroup(group, [cal])
        await world.settle()
        #expect(cal.pendingGroupIDs == [group])
        #expect(await cal.stores(earlier))
        #expect(await cal.stores(bobsEarlier))
        #expect(!cal.sees(earlier))         // pending: stored, not shown
        cal.acceptGroup(group)
        await world.settle()
        #expect(cal.sees(earlier))
        #expect(cal.sees(bobsEarlier))

        // Later posts, by any member, arrive at once.
        let later = bob.post("After Cal joined", to: .group(group))
        await world.settle()
        #expect(cal.sees(later))
        #expect(cal.feedTexts.prefix(3) == ["After Cal joined", "Bob, before Cal joined", "Before Cal joined"])
    }

    /// Cal is away when Ada adds him, and Ada is away when he returns. Bob, who already holds the
    /// roster with Cal in it, posts meanwhile. Cal learns of the group when Ada is back.
    @Test func aMemberAddedWhileAwayLearnsOfTheGroupOnceTheOwnerIsReachable() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        let group = await world.group(owner: ada, members: [bob])
        await world.befriend(ada, cal)
        let earlier = ada.post("Before Cal joined", to: .group(group))
        await world.settle()

        cal.goOffline()
        ada.addToGroup(group, [cal])
        await world.settle()
        ada.goOffline()
        cal.comeOnline()
        let meanwhile = bob.post("While Ada is away", to: .group(group))
        await world.settle()
        // Only Ada can tell Cal about the group (nobody else is known to serve it).
        #expect(cal.pendingGroupIDs.isEmpty)
        #expect(await cal.stores(meanwhile) == false)

        ada.comeOnline()
        await world.settle()
        #expect(cal.pendingGroupIDs == [group])
        cal.acceptGroup(group)
        await world.settle()
        #expect(cal.sees(earlier))
        #expect(cal.sees(meanwhile))        // held until the roster came, then filed
    }

    @Test func aRemovedMemberSeesNothingFurtherAndIsRefusedByEveryMember() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        let group = await world.group(owner: ada, members: [bob, cal])
        let before = ada.post("Before", to: .group(group))
        await world.settle()
        #expect(cal.sees(before))

        ada.removeFromGroup(group, cal)
        await world.settle()
        #expect(cal.groupIDs.isEmpty)
        #expect(!cal.sees(before))          // the group's scope is no longer readable
        #expect(!cal.audienceChoices.contains("Hill Street"))

        let short = ada.post("After, short", to: .group(group))
        let long = ada.post(Self.longText + " after", to: .group(group))
        let bobs = bob.post("Bob after", to: .group(group))
        await world.settle()
        for member in [ada, bob] {
            cal.store.send(.sync(.pullScope(.circle(group), from: member.me)))
        }
        await world.settle()
        for id in [short, long, bobs] {
            #expect(await cal.stores(id) == false)
            #expect(!cal.sees(id))
            #expect(bob.sees(id))
        }
    }

    // MARK: - Membership changes

    @Test func aLeaveProducesANewRosterFromTheOwnerEvenIfTheOwnerWasOffline() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        let group = await world.group(owner: ada, members: [bob, cal])

        ada.goOffline()
        bob.leaveGroup(group)
        await world.settle()
        // Bob's own app drops it at once; nobody else's has changed yet.
        #expect(bob.groupIDs.isEmpty)
        #expect(cal.members(of: group)?.contains(bob.me) == true)

        ada.comeOnline()
        await world.settle()
        #expect(ada.members(of: group) == [ada.me, cal.me])
        #expect(cal.members(of: group) == [ada.me, cal.me])
        #expect(ada.group(group)?.revision == 2)

        let after = ada.post("After Bob left", to: .group(group))
        await world.settle()
        #expect(cal.sees(after))
        #expect(await bob.stores(after) == false)
    }

    @Test func outOfOrderRostersSettleOnTheHigherRevision() async throws {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let group = await world.group(owner: ada, members: [bob])

        bob.goOffline()
        ada.renameGroup(group, to: "Elm Street")
        await world.settle()
        ada.renameGroup(group, to: "Oak Street")
        await world.settle()
        let rosters = try await ada.recordStore.records(.circle(group))
            .compactMap { $0.decode(RosterBody.self) }
        let rev2 = try #require(rosters.first { $0.body.revision == 2 })
        let rev3 = try #require(rosters.first { $0.body.revision == 3 })

        // The wire hands Bob the newer roster first, then the older one.
        bob.comeOnline()
        bob.store.send(.sync(.mesh(.recordReceived(try #require(RecordEnvelope(rev3)).bytes, from: ada.me))))
        bob.store.send(.sync(.mesh(.recordReceived(try #require(RecordEnvelope(rev2)).bytes, from: ada.me))))
        await world.settle()
        #expect(bob.group(group)?.name == "Oak Street")
        #expect(bob.group(group)?.revision == 3)
        #expect(bob.audienceChoices.last == "Oak Street")
        #expect(ada.group(group)?.name == "Oak Street")
    }

    @Test func deleteRemovesTheGroupForEveryone() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        let group = await world.group(owner: ada, members: [bob, cal])
        let post = bob.post("Last one", to: .group(group))
        await world.settle()
        #expect(cal.sees(post))

        ada.deleteGroup(group)
        await world.settle()
        for phone in [ada, bob, cal] {
            #expect(phone.groupIDs.isEmpty)
            #expect(phone.pendingGroupIDs.isEmpty)
            #expect(!phone.audienceChoices.contains("Hill Street"))
            #expect(!phone.sees(post))
        }
    }

    @Test func twoMembersWhoAreNotFriendsSeeEachOthersGroupPostsButNotTheirFriendsPosts() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        let group = await world.group(owner: ada, members: [bob, cal])

        let inGroup = bob.post("To the street", to: .group(group))
        let toFriends = bob.post("To my friends only")
        await world.settle()
        #expect(cal.sees(inGroup))
        #expect(cal.feedItem(inGroup)?.author == bob.me)
        #expect(!cal.sees(toFriends))
        #expect(await cal.stores(toFriends) == false)
        #expect(ada.sees(toFriends))
    }

    /// The group route to a friend request: a member who is not my friend, opened from the member
    /// list, gets Add Friend, and the request arrives.
    @Test func aMemberWhoIsNotMyFriendCanBeSentARequestFromTheMemberList() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        let group = await world.group(owner: ada, members: [bob, cal])

        bob.tapMember(cal, in: group)
        await world.settle()
        #expect(bob.presentedProfile?.person == cal.me)
        #expect(bob.presentedProfile?.displayName == "Cal")
        #expect(bob.presentedProfile?.primaryButton == .addFriend)
        bob.tapAddFriendInPresentedProfile()
        await world.settle()
        #expect(bob.presentedProfile?.primaryButton == .requested)
        #expect(cal.requests == [bob.me])
        cal.acceptRequest(from: bob)
        await world.settle()
        #expect(bob.friends.contains(cal.me))
        #expect(cal.friends.contains(bob.me))
    }

    @Test func aMembersCommentOnAGroupPostIsSeenByAllMembers() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        let dan = await world.phone("Dan")      // Bob's friend, not in the group
        await world.befriend(bob, dan)
        let group = await world.group(owner: ada, members: [bob, cal])

        let post = ada.post("Bring a chair", to: .group(group))
        await world.settle()
        cal.comment(on: post, "I'll bring two")
        bob.react(on: post, "👍")
        await world.settle()
        for member in [ada, bob, cal] {
            #expect(member.feedItem(post)?.comments.map(\.text) == ["I'll bring two"])
            #expect(member.feedItem(post)?.reactions["👍"] == 1)
        }
        #expect(dan.store.withState { !$0.feed.records.values.contains { $0.envelope.kind == .comment } })
    }

    @Test func aForgedRosterFromANonOwnerChangesNothingForAnyone() async throws {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        let eve = await world.phone("Eve")
        let group = await world.group(owner: ada, members: [bob, cal])
        let nonce = try #require(ada.group(group)?.nonce)

        // Bob signs a "roster" for Ada's group, revision 99, with himself and Eve.
        let forged = try #require(RecordEnvelope(try bob.signer.sign(
            RosterBody(circle: group, kind: .group, name: "Bob's now", members: [bob.me, eve.me], revision: 99,
                       nonce: nonce),
            kind: .roster, scope: .circle(group), issuedAt: 1_800_000_100_000)))
        bob.store.send(.sync(.publish(forged)))
        for phone in [ada, cal, eve] {
            phone.store.send(.sync(.mesh(.recordReceived(forged.bytes, from: bob.me))))
        }
        await world.settle()
        for phone in [ada, bob, cal] {
            #expect(phone.group(group)?.name == "Hill Street")
            #expect(phone.group(group)?.revision == 1)
            #expect(phone.members(of: group) == [ada.me, bob.me, cal.me])
            #expect(await phone.stores(forged.id) == false)
        }
        #expect(eve.groupIDs.isEmpty && eve.pendingGroupIDs.isEmpty)
        #expect(await eve.stores(forged.id) == false)
    }

    // MARK: - Accept and decline (local)

    @Test func aGroupIAmAddedToWaitsForAcceptBeforeItsPostsShow() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        await world.befriend(ada, bob)
        let group = ada.createGroup("Hill Street", with: [bob])
        await world.settle()

        #expect(bob.pendingLines == ["Ada added you to Hill Street"])
        #expect(bob.groupIDs.isEmpty)
        let post = ada.post("Welcome!", to: .group(group))
        await world.settle()
        #expect(await bob.stores(post))
        #expect(!bob.sees(post))
        #expect(!bob.audienceChoices.contains("Hill Street"))

        bob.acceptGroup(group)
        await world.settle()
        #expect(bob.pendingLines.isEmpty)
        #expect(bob.groupIDs == [group])
        #expect(bob.sees(post))
        #expect(bob.badge(post) == "Hill Street")
        #expect(bob.audienceChoices == ["Public", "Friends", "Hill Street"])

        // Accepting is remembered across a relaunch.
        await bob.relaunch()
        await world.settle()
        #expect(bob.groupIDs == [group])
        #expect(bob.pendingGroupIDs.isEmpty)
        #expect(bob.sees(post))
    }

    @Test func declineLeavesTheGroupForEveryone() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        await world.befriend(ada, bob)
        await world.befriend(ada, cal)
        let group = ada.createGroup("Hill Street", with: [bob, cal])
        await world.settle()

        bob.declineGroup(group)
        await world.settle()
        #expect(bob.pendingGroupIDs.isEmpty)
        #expect(bob.groupIDs.isEmpty)
        #expect(ada.members(of: group) == [ada.me, cal.me])

        let after = ada.post("Without Bob", to: .group(group))
        await world.settle()
        #expect(await bob.stores(after) == false)
        #expect(await cal.stores(after))
    }

    // MARK: - Known gap from the groups lane: a replayed leave

    /// Bob leaves, Ada answers, later adds him back. When Ada's app relaunches, every stored record
    /// is replayed in `issuedAt` order, Bob's old leave included: it must not remove him again.
    @Test func aLeaveReplayedAfterItsAuthorWasReAddedDoesNotRemoveThemAgain() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        let group = await world.group(owner: ada, members: [bob, cal])

        bob.leaveGroup(group)
        await world.settle()
        #expect(ada.members(of: group) == [ada.me, cal.me])
        await world.wait(seconds: 2)
        ada.addToGroup(group, [bob])
        await world.settle()
        bob.acceptGroup(group)
        await world.settle()
        #expect(ada.members(of: group) == [ada.me, bob.me, cal.me])
        let revision = ada.group(group)?.revision

        await ada.relaunch()
        await world.settle()
        #expect(ada.members(of: group) == [ada.me, bob.me, cal.me])
        #expect(ada.group(group)?.revision == revision)
        #expect(bob.groupIDs == [group])
        let post = cal.post("Bob is back", to: .group(group))
        await world.settle()
        #expect(bob.sees(post))
    }

    // MARK: - Cost

    @Test(arguments: [2, 3, 5])
    func costGuardAShortPostToAnNMemberGroupIsNMinusOneDeliveriesAndNoPulls(members: Int) async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        var others: [AppPhone] = []
        for index in 0..<(members - 1) {
            others.append(await world.phone("Member \(index)"))
        }
        let group = await world.group(owner: ada, members: others)
        await world.settle()

        let deliveries = world.totalDeliveries
        let pulls = world.totalPulls
        let post = ada.post("Short and sweet", to: .group(group))
        await world.settle()
        #expect(others.allSatisfy { $0.sees(post) })
        #expect(world.totalDeliveries - deliveries == members - 1)
        #expect(world.totalPulls - pulls == 0)
    }
}

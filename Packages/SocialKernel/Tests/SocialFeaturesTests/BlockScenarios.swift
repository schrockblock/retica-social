import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
import SocialNotify
@testable import SocialFeatures

/// The blocking scenarios (`docs/testing/block-scenarios.md`): whole phones (`AppWorld`, with the
/// shipped `MeshClient.blocking` decorator and a real in-memory `BlockStore` per phone). Ada always
/// blocks Bob; Cal (and, where a stranger is needed, Eve) is the person on the other side of the
/// boundary, for whom the same event still gets through.
@MainActor
@Suite(.serialized) struct BlockScenarios {
    static let longText = PostScenarios.longText

    /// Who Bob is to Ada when she blocks him (the matrix's rows).
    enum Relation: String, CaseIterable, Sendable, CustomTestStringConvertible {
        /// No tie at all.
        case stranger
        /// Bob sent Ada a friend request she has not answered.
        case requester
        /// Ada sent Bob a friend request he has not answered.
        case requested
        /// Mutual friends (Cal is Ada's friend too).
        case friend
        /// Both in Cal's group; not friends with each other.
        case coMember
        /// Bob owns a group Ada (and Cal) accepted; Bob unfriended Ada afterwards.
        case groupOwner
        /// Ada owns a group Bob (and Cal) accepted; Ada unfriended Bob afterwards.
        case groupMember

        var testDescription: String { rawValue }
        var sharesAGroup: Bool { [.coMember, .groupOwner, .groupMember].contains(self) }
    }

    struct Setup {
        let world: AppWorld
        let ada: AppPhone
        let bob: AppPhone
        let cal: AppPhone
        let group: CircleID?
    }

    func setUp(_ relation: Relation) async -> Setup {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        var group: CircleID?
        switch relation {
        case .stranger:
            break
        case .requester:
            bob.scanCode(of: ada)
            await world.settle()
        case .requested:
            ada.scanCode(of: bob)
            await world.settle()
        case .friend:
            await world.befriend(ada, bob)
            await world.befriend(ada, cal)
        case .coMember:
            group = await world.group(owner: cal, members: [ada, bob])
        case .groupOwner:
            group = await world.group(owner: bob, members: [ada, cal])
            bob.unfriend(ada)
            bob.closeFriendsTabProfiles()
            await world.settle()
        case .groupMember:
            group = await world.group(owner: ada, members: [bob, cal])
            ada.unfriend(bob)
            ada.closeFriendsTabProfiles()
            await world.settle()
        }
        return Setup(world: world, ada: ada, bob: bob, cal: cal, group: group)
    }

    nonisolated static let groupRows: [Relation] = [.coMember, .groupOwner, .groupMember]

    // MARK: - Every row: friend request, banner, pull to me, after unblock, cost

    @Test(arguments: Relation.allCases)
    func aBlockedPersonsFriendRequestNeverShowsAndAnothersDoes(_ relation: Relation) async {
        let s = await setUp(relation)
        let eve = await s.world.phone("Eve")
        if relation == .requester { #expect(s.ada.requests == [s.bob.me]) }
        s.ada.block(s.bob)
        await s.world.settle()
        #expect(s.ada.requests.isEmpty)
        s.bob.scanCode(of: s.ada)      // a new request (or, for `requested`, an accept)
        eve.scanCode(of: s.ada)
        await s.world.settle()
        #expect(s.ada.requests == [eve.me])
        #expect(!s.ada.friends.contains(s.bob.me))
    }

    @Test(arguments: Relation.allCases)
    func aBlockedPersonGetsNoBannerNameOrKeyAndOthersStillDo(_ relation: Relation) async throws {
        let s = await setUp(relation)
        let before = try #require(s.ada.snapshot)
        // Where Ada holds a record Bob wrote (a friendship record), his key was in the snapshot, so
        // the check below means something. (In `coMember` Ada has stored nothing of Bob's yet.)
        if [.friend, .groupOwner, .groupMember].contains(relation) {
            #expect(before.keys[s.bob.me.hex] == s.bob.signer.publicKey)
        }
        s.ada.block(s.bob)
        await s.world.settle()
        let snapshot = try #require(s.ada.snapshot)
        #expect(snapshot.blocked == [s.bob.me.bytes])
        #expect(snapshot.names[s.bob.me.hex] == nil)
        #expect(snapshot.keys[s.bob.me.hex] == nil)
        func request(from signer: Signer) throws -> RecordEnvelope {
            try #require(RecordEnvelope(try signer.sign(FriendRequestBody(to: s.ada.me), kind: .friendRequest,
                                                        scope: .direct(s.ada.me, signer.identity),
                                                        issuedAt: 1_800_000_100_000)))
        }
        #expect(NotifyJudge.decide(.inline(recordJSON: try request(from: s.bob.signer).bytes), snapshot: snapshot) == .silent)
        let cals = NotifyJudge.decide(.inline(recordJSON: try request(from: s.cal.signer).bytes), snapshot: snapshot)
        #expect(cals != .silent)
    }

    @Test(arguments: Relation.allCases)
    func myServeRefusesABlockedPersonAndStillServesOthers(_ relation: Relation) async {
        let s = await setUp(relation)
        s.ada.block(s.bob)
        await s.world.settle()
        s.ada.post("Ada after the block", to: .everyone)
        await s.world.settle()
        let bobsPulls = s.world.fabric.pulls(by: s.bob.me)
        s.bob.openProfile(s.ada)
        s.cal.openProfile(s.ada)
        await s.world.settle()
        #expect(s.world.fabric.pulls(by: s.bob.me) > bobsPulls)   // Ada was reached, and answered nothing
        #expect(s.bob.presentedProfile?.timeline.map(\.text).contains("Ada after the block") == false)
        #expect(s.cal.presentedProfile?.timeline.map(\.text).contains("Ada after the block") == true)
    }

    @Test(arguments: Relation.allCases)
    func unblockingShowsWhatWasHiddenButRestoresNoFriendship(_ relation: Relation) async {
        let s = await setUp(relation)
        s.ada.block(s.bob)
        await s.world.settle()
        s.ada.unblock(s.bob)
        await s.world.settle()
        #expect(s.ada.blockedList.isEmpty)
        s.ada.openProfile(s.bob)
        #expect(s.ada.presentedProfile?.isBlocked == false)
        switch relation {
        case .stranger, .coMember, .groupOwner, .groupMember:
            #expect(s.ada.presentedProfile?.primaryButton == .addFriend)
        case .requester:
            #expect(s.ada.requests == [s.bob.me])               // their request shows again
            #expect(s.ada.presentedProfile?.primaryButton == .accept)
        case .requested:
            #expect(s.ada.sent == [s.bob.me])                   // my request shows again
            #expect(s.ada.presentedProfile?.primaryButton == .requested)
        case .friend:
            #expect(!s.ada.friends.contains(s.bob.me))          // ended by the block, stays ended
            #expect(s.ada.presentedProfile?.primaryButton == .addFriend)
        }
        if let group = s.group {
            // What Bob posts now reaches Ada again.
            let post = s.bob.post("Bob after the unblock", to: .group(group))
            await s.world.settle()
            #expect(s.ada.sees(post))
        }
    }

    /// Guard: blocking sends at most the unfriend and one Friends roster (when we were friends), and
    /// nothing at all otherwise; it makes no pull.
    @Test(arguments: Relation.allCases)
    func costGuardBlockingSendsAtMostTheUnfriendAndOneRoster(_ relation: Relation) async {
        let s = await setUp(relation)
        s.ada.openProfile(s.bob)
        await s.world.settle()
        let others = s.world.phones.filter { $0 !== s.ada }
        let before = others.map { s.world.fabric.deliveries(to: $0.me) }
        let pulls = s.world.fabric.pulls(by: s.ada.me)
        s.ada.tapBlockInPresentedProfile()
        await s.world.settle()
        let sent = zip(others, before).map { s.world.fabric.deliveries(to: $0.me) - $1 }
        let expected = others.map { phone -> Int in
            guard relation == .friend else { return 0 }
            return phone === s.bob ? 2 : 1                   // Bob: unfriend + roster; Cal: roster
        }
        #expect(sent == expected)
        #expect(s.world.fabric.pulls(by: s.ada.me) == pulls)
    }

    // MARK: - Group rows: posts, comments and reactions, nudges, my posts

    @Test(arguments: groupRows)
    func aBlockedCoMembersGroupPostsAreHiddenAndOtherMembersShow(_ relation: Relation) async throws {
        let s = await setUp(relation)
        let group = try #require(s.group)
        s.ada.block(s.bob)
        await s.world.settle()
        let bobs = s.bob.post("Bob in the group", to: .group(group))
        let cals = s.cal.post("Cal in the group", to: .group(group))
        await s.world.settle()
        #expect(!s.ada.sees(bobs))
        #expect(s.ada.sees(cals))
        #expect(s.ada.groupPageTexts(group) == ["Cal in the group"])
        // Fetched again from Cal, who holds it: stored now, still hidden.
        s.ada.store.send(.feed(.refreshPulled))
        await s.world.settle()
        #expect(await s.ada.stores(bobs))
        #expect(!s.ada.sees(bobs))
        #expect(s.ada.groupPageTexts(group) == ["Cal in the group"])
    }

    @Test(arguments: groupRows)
    func aBlockedCoMembersCommentAndReactionOnMyPostAreHiddenAndOthersShow(_ relation: Relation) async throws {
        let s = await setUp(relation)
        let group = try #require(s.group)
        let mine = s.ada.post("Ada's group post", to: .group(group))
        await s.world.settle()
        #expect(s.bob.sees(mine))
        s.ada.block(s.bob)
        await s.world.settle()
        s.bob.comment(on: mine, "Bob says")
        s.bob.react(on: mine, "👍")
        s.cal.comment(on: mine, "Cal says")
        s.cal.react(on: mine, "❤️")
        await s.world.settle()
        #expect(s.ada.feedItem(mine)?.comments.map(\.text) == ["Cal says"])
        #expect(s.ada.feedItem(mine)?.reactions == ["❤️": 1])
        // Fetched again from Cal: stored, still hidden.
        s.ada.store.send(.feed(.refreshPulled))
        await s.world.settle()
        #expect(s.ada.feedItem(mine)?.comments.map(\.text) == ["Cal says"])
        #expect(s.ada.feedItem(mine)?.reactions == ["❤️": 1])
        #expect(s.cal.feedItem(mine)?.comments.count == 2)   // Cal sees both: the block is Ada's alone
    }

    @Test(arguments: groupRows)
    func aBlockedCoMembersNudgeCostsMeNoPullAndAnothersIsPulled(_ relation: Relation) async throws {
        let s = await setUp(relation)
        let group = try #require(s.group)
        s.ada.block(s.bob)
        await s.world.settle()
        let pulls = s.world.fabric.pulls(by: s.ada.me)
        let bobs = s.bob.post("Bob: " + Self.longText, to: .group(group))
        await s.world.settle()
        #expect(s.world.fabric.pulls(by: s.ada.me) == pulls)
        #expect(!s.ada.sees(bobs))
        let cals = s.cal.post("Cal: " + Self.longText, to: .group(group))
        await s.world.settle()
        #expect(s.world.fabric.pulls(by: s.ada.me) > pulls)  // a nudge, pulled
        #expect(s.ada.sees(cals))
    }

    @Test(arguments: groupRows)
    func myNewGroupPostIsNotSentToABlockedCoMemberAndIsToOthers(_ relation: Relation) async throws {
        let s = await setUp(relation)
        let group = try #require(s.group)
        s.ada.block(s.bob)
        await s.world.settle()
        let bobsPackets = s.world.fabric.deliveries(to: s.bob.me)
        let mine = s.ada.post("Ada after the block", to: .group(group))
        await s.world.settle()
        #expect(s.world.fabric.deliveries(to: s.bob.me) == bobsPackets)
        #expect(!s.bob.sees(mine))
        #expect(s.cal.sees(mine))
    }

    // MARK: - Events

    /// A blocked person is neither counted nor named on an event I can see (Cal's, in the group):
    /// their "going" leaves my count at once, their later "Can't go" never shows, and Cal still
    /// sees both. Unblocking brings them back.
    @Test(arguments: [Relation.coMember, .groupMember])
    func aBlockedPersonIsNeitherCountedNorNamedOnAnEvent(_ relation: Relation) async throws {
        let s = await setUp(relation)
        let group = try #require(s.group)
        let post = s.cal.postEvent("Potluck", start: EventScenarios.start, place: "Elm St", to: .group(group))
        await s.world.settle()
        s.bob.answer(post, .going)
        await s.world.tick()
        s.cal.answer(post, .going)
        await s.world.settle()
        #expect(s.ada.event(post)?.going == [s.bob.me, s.cal.me])
        s.ada.block(s.bob)
        #expect(s.ada.event(post)?.going == [s.cal.me])        // at once
        await s.world.settle()
        s.bob.answer(post, .cantGo)
        await s.world.settle()
        #expect(s.ada.event(post)?.going == [s.cal.me])
        #expect(s.ada.event(post)?.cantGo == [])
        s.ada.openGroup(group)
        #expect(s.ada.store.withState { $0.groups.detail?.items[id: post]?.event?.cantGo } == [])
        #expect(s.cal.event(post)?.cantGo == [s.bob.me])        // the block is Ada's alone
        s.ada.unblock(s.bob)
        await s.world.settle()
        withKnownIssue("""
            An answer a blocked person gives while blocked is dropped on arrival (MeshClient.blocking, \
            BlockingMesh.swift, incoming inline records by a blocked author), so on unblock the fold \
            has only their answer from before the block: Ada sees Bob as going though he said \
            Can't go, until something refetches the post's scope. Owner to decide: refetch the \
            scopes a person shares with me on unblock, or accept it as for posts.
            """) {
            #expect(s.ada.event(post)?.going == [s.cal.me])
            #expect(s.ada.event(post)?.cantGo == [s.bob.me])
        }
        // A pull to refresh fetches it from Cal.
        s.ada.store.send(.feed(.refreshPulled))
        await s.world.settle()
        #expect(s.ada.event(post)?.going == [s.cal.me])
        #expect(s.ada.event(post)?.cantGo == [s.bob.me])
    }

    /// The same on Cal's Friends or Public event, where Bob and I are both Cal's friends and
    /// strangers to each other (blocking a friend of mine would first unfriend him, so on a Friends
    /// event of MINE he could no longer answer at all; on Cal's he still can).
    @Test(arguments: [false, true])
    func aBlockedStrangerIsNeitherCountedNorNamedOnAFriendsOrPublicEvent(isPublic: Bool) async throws {
        let audience: AppPhone.Audience = isPublic ? .everyone : .friends
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        await world.befriend(cal, ada)
        await world.befriend(cal, bob)
        let post = cal.postEvent("Potluck", start: EventScenarios.start, place: "Elm St", to: audience)
        await world.settle()
        bob.answer(post, .going)
        await world.tick()
        cal.answer(post, .going)
        await world.settle()
        #expect(ada.event(post)?.going == [bob.me, cal.me])
        ada.block(bob)
        #expect(ada.event(post)?.going == [cal.me])        // at once
        await world.settle()
        bob.answer(post, .cantGo)
        await world.settle()
        #expect(ada.event(post)?.going == [cal.me])
        #expect(ada.event(post)?.cantGo == [])
        #expect(cal.event(post)?.cantGo == [bob.me])        // the block is Ada's alone
        ada.unblock(bob)
        await world.settle()
        withKnownIssue("Known issue 1: an answer given while blocked is dropped on arrival (see the group rows)") {
            #expect(ada.event(post)?.going == [cal.me])
            #expect(ada.event(post)?.cantGo == [bob.me])
        }
        ada.store.send(.feed(.refreshPulled))
        await world.settle()
        #expect(ada.event(post)?.going == [cal.me])
        #expect(ada.event(post)?.cantGo == [bob.me])
    }

    /// A blocked host's event leaves my feed and "Coming up", and their change to it is silent on
    /// my phone though I was going; Cal, also going, is told.
    @Test func aBlockedHostsEventLeavesAndTheirChangeIsSilent() async throws {
        let s = await setUp(.groupOwner)
        let group = try #require(s.group)
        let post = s.bob.postEvent("Potluck", start: EventScenarios.start, place: "Elm St", to: .group(group))
        await s.world.settle()
        s.ada.answer(post, .going)
        s.cal.answer(post, .going)
        await s.world.settle()
        #expect(s.ada.snapshot?.going?[post.hex] != nil)
        s.ada.block(s.bob)
        await s.world.settle()
        #expect(!s.ada.sees(post))
        #expect(!s.ada.upcoming().contains(post))
        s.bob.editEvent(post, to: EventScenarios.moved)
        await s.world.settle()
        let change = try #require(await s.bob.newestRecord(.eventEdit, in: .circle(group)))
        #expect(s.ada.notification(for: change) == .silent)
        #expect(s.cal.notification(for: change) != .silent)
        #expect(s.cal.event(post)?.details == EventScenarios.moved)
    }

    // MARK: - Friend row

    @Test func aBlockedFriendIsUnfriendedAndNeitherGetsTheOthersNewPosts() async {
        let s = await setUp(.friend)
        s.ada.block(s.bob)
        await s.world.settle()
        #expect(!s.ada.friends.contains(s.bob.me))
        #expect(!s.bob.friends.contains(s.ada.me))
        #expect(s.ada.friends == [s.cal.me])
        // Bob pulled the roster that dropped him (served though he is blocked): my friends list is
        // no longer his to read.
        #expect(s.bob.friendsListOnProfile(of: s.ada) == nil)
        s.bob.closeFriendsTabProfiles()
        let adaFriends = s.ada.post("Ada to friends")
        let adaPublic = s.ada.post("Ada in public", to: .everyone)
        let bobFriends = s.bob.post("Bob to friends")
        let bobPublic = s.bob.post("Bob in public", to: .everyone)
        await s.world.settle()
        #expect(!s.bob.sees(adaFriends) && !s.bob.sees(adaPublic))
        #expect(s.cal.sees(adaFriends) && s.cal.sees(adaPublic))
        #expect(!s.ada.sees(bobFriends) && !s.ada.sees(bobPublic))
    }

    /// After the block Bob's app no longer shows my Friends posts (the unfriend took my Friends
    /// circle out of his feed), so he has no button to comment with. His phone still holds the post,
    /// so a comment and a reaction are signed and handed to his sync layer as his app would.
    @Test func aBlockedFriendsCommentAndReactionOnMyOlderPostAreHidden() async throws {
        let s = await setUp(.friend)
        let old = s.ada.post("Before the block")
        await s.world.settle()
        #expect(s.bob.sees(old))
        s.ada.block(s.bob)
        await s.world.settle()
        #expect(!s.bob.sees(old))
        let scope = SocialKernel.Scope.circle(FriendsCircle.id(of: s.ada.me))
        let comment = RecordEnvelope(try s.bob.signer.sign(CommentBody(post: old, text: "Bob after"), kind: .comment,
                                                           scope: scope, issuedAt: 1_800_000_100_000))
        let reaction = RecordEnvelope(try s.bob.signer.sign(ReactionBody(target: old, emoji: "👍"), kind: .reaction,
                                                            scope: scope, issuedAt: 1_800_000_100_000))
        s.bob.store.send(.sync(.publish(try #require(comment))))
        s.bob.store.send(.sync(.publish(try #require(reaction))))
        s.cal.comment(on: old, "Cal after")
        s.cal.react(on: old, "❤️")
        await s.world.settle()
        #expect(s.ada.feedItem(old)?.comments.map(\.text) == ["Cal after"])
        #expect(s.ada.feedItem(old)?.reactions == ["❤️": 1])
    }

    /// Group add: only a friend can add me, so this is the friend row. A pending group of Bob's
    /// leaves at once, and one he makes while he has not yet heard of the block never shows.
    @Test func aGroupABlockedPersonAddsMeToIsNeverPending() async {
        let s = await setUp(.friend)
        await s.world.befriend(s.bob, s.cal)
        let early = s.bob.createGroup("Early", with: [s.ada, s.cal])
        await s.world.settle()
        #expect(s.ada.pendingGroupIDs == [early])
        s.bob.goOffline()
        s.ada.block(s.bob)
        #expect(s.ada.pendingGroupIDs.isEmpty)                // at once
        await s.world.settle()
        let late = s.bob.createGroup("Late", with: [s.ada, s.cal])
        s.bob.comeOnline()
        await s.world.settle()
        s.ada.store.send(.feed(.refreshPulled))
        await s.world.settle()
        #expect(s.ada.pendingGroupIDs.isEmpty)
        #expect(Set(s.cal.pendingGroupIDs) == [early, late])
        s.ada.unblock(s.bob)
        #expect(s.ada.pendingGroupIDs == [early])             // at once
    }

    // MARK: - Roster changes by a blocked owner, and a blocked member of my group

    @Test func aBlockedOwnersRenameAndRemovalStillApply() async throws {
        let s = await setUp(.groupOwner)
        let group = try #require(s.group)
        s.ada.block(s.bob)
        await s.world.settle()
        s.bob.renameGroup(group, to: "Hill Road")
        await s.world.settle()
        #expect(s.ada.group(group)?.name == "Hill Road")
        s.bob.removeFromGroup(group, s.ada)
        await s.world.settle()
        #expect(!s.ada.groupIDs.contains(group))
        #expect(s.cal.members(of: group) == [s.bob.me, s.cal.me])
    }

    /// The same, in a group of two: the owner's rename roster travels as a nudge, the only member who
    /// can serve it is the owner, and a pull from a blocked owner throws, so it never arrives. (A
    /// removal roster lists one member and fits a packet: that one does arrive.)
    @Test func aBlockedOwnersRenameOfATwoPersonGroupStillApplies() async throws {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let group = await world.group(owner: bob, members: [ada])
        bob.unfriend(ada)
        bob.closeFriendsTabProfiles()
        await world.settle()
        ada.block(bob)
        await world.settle()
        bob.renameGroup(group, to: "Hill Road")
        await world.settle()
        let rename = try #require(try await bob.recordStore.records(.circle(group)).last { $0.kind == .roster })
        #expect(!world.fabric.travelsInline(rename))
        ada.store.send(.feed(.refreshPulled))
        await world.settle()
        withKnownIssue("""
            A pull from a blocked server throws (MeshClient.blocking, plan decision 2) and a group \
            roster is usually a nudge, so in a group whose only reachable other member is the blocked \
            owner, their roster changes never reach me (BlockingMesh.swift, `client.pull`). Owner to \
            decide: let a pull from a blocked server through for membership records only, or accept it.
            """) {
            #expect(ada.group(group)?.name == "Hill Road")
        }
    }

    @Test func aBlockedMemberStaysInMyGroupUntilIRemoveThemAndLearnsOfTheRemoval() async throws {
        let s = await setUp(.groupMember)
        let group = try #require(s.group)
        s.ada.block(s.bob)
        await s.world.settle()
        #expect(s.ada.members(of: group)?.contains(s.bob.me) == true)
        #expect(s.bob.groupIDs.contains(group))
        s.ada.removeFromGroup(group, s.bob)
        await s.world.settle()
        #expect(s.ada.members(of: group) == [s.ada.me, s.cal.me])
        #expect(!s.bob.groupIDs.contains(group))              // the removal roster still reached him
    }

    @Test func aBlockedMemberWhoLeavesMyGroupIsStillTakenOut() async throws {
        let s = await setUp(.groupMember)
        let group = try #require(s.group)
        s.ada.block(s.bob)
        await s.world.settle()
        s.bob.leaveGroup(group)
        await s.world.settle()
        #expect(s.ada.members(of: group) == [s.ada.me, s.cal.me])
        #expect(s.cal.members(of: group) == [s.ada.me, s.cal.me])
    }

    // MARK: - What the person sees on the screens

    @Test func aBlockedPersonsOldPostsAndCommentsLeaveAtOnceAndReturnOnUnblock() async throws {
        let s = await setUp(.coMember)
        let group = try #require(s.group)
        let bobs = s.bob.post("Bob before", to: .group(group))
        let mine = s.ada.post("Ada before", to: .group(group))
        await s.world.settle()
        s.bob.comment(on: mine, "Bob's comment")
        await s.world.settle()
        #expect(s.ada.sees(bobs))
        #expect(s.ada.feedItem(mine)?.comments.map(\.text) == ["Bob's comment"])
        s.ada.openGroup(group)
        s.ada.block(s.bob)
        // No settling: at once.
        #expect(!s.ada.sees(bobs))
        #expect(s.ada.feedItem(mine)?.comments.isEmpty == true)
        #expect(s.ada.store.withState { $0.groups.detail?.items.map(\.text) } == ["Ada before"])
        s.ada.unblock(s.bob)
        #expect(s.ada.sees(bobs))
        #expect(s.ada.feedItem(mine)?.comments.map(\.text) == ["Bob's comment"])
        #expect(s.ada.store.withState { $0.groups.detail?.items.count } == 2)
    }

    @Test func aBlockedProfileShowsOnlyTheNameAndUnblock() async {
        let s = await setUp(.friend)
        s.bob.post("Bob in public", to: .everyone)
        await s.world.settle()
        s.ada.openProfile(s.bob)
        #expect(s.ada.presentedProfile?.timeline.isEmpty == false)
        #expect(s.ada.presentedProfile?.blockMenu == .block)
        s.ada.store.send(.profile(.presented(.blockTapped)))
        #expect(s.ada.presentedProfile?.confirmation != nil)
        s.ada.store.send(.profile(.presented(.confirmation(.presented(.block)))))
        await s.world.settle()
        let profile = s.ada.presentedProfile
        #expect(profile?.displayName == "Bob")
        #expect(profile?.isBlocked == true)
        #expect(profile?.primaryButton == .unblock)
        #expect(profile?.blockMenu == .unblock)
        #expect(profile?.friends == nil)
        #expect(profile?.timeline.isEmpty == true)
        s.ada.store.send(.profile(.presented(.addFriendTapped)))
        await s.world.settle()
        #expect(s.ada.sent.isEmpty)
        // Opening it again fetches nothing, from Bob or from anyone else (Cal, my friend).
        let pulls = s.world.fabric.pulls(by: s.ada.me)
        s.ada.openProfile(s.bob)
        await s.world.settle()
        #expect(s.world.fabric.pulls(by: s.ada.me) == pulls)
        s.ada.store.send(.profile(.presented(.unblockTapped)))
        #expect(s.ada.presentedProfile?.isBlocked == false)
        #expect(s.ada.presentedProfile?.primaryButton == .addFriend)
        #expect(s.ada.blockedList.isEmpty)
    }

    @Test func theBlockedPeopleListIsNewestFirstAndUnblocksFromEachRow() async throws {
        let s = await setUp(.stranger)
        #expect(s.ada.store.withState { $0.blocked.isEmpty })
        s.ada.block(s.bob)
        await s.world.wait(seconds: 2)
        s.ada.block(s.cal)
        #expect(s.ada.blockedList == [s.cal.me, s.bob.me])
        s.ada.store.send(.blocked(.unblockTapped(s.bob.me)))
        await s.world.settle()
        #expect(s.ada.blockedList == [s.cal.me])
        s.ada.store.send(.blocked(.unblockTapped(s.cal.me)))
        await s.world.settle()
        #expect(s.ada.store.withState { $0.blocked.isEmpty })
        #expect(try await s.ada.blockStore.all().isEmpty)
    }

    @Test func iCannotBlockMyself() async {
        let s = await setUp(.stranger)
        #expect(s.ada.store.withState { $0.meProfile.blockMenu } == .none)
        s.ada.store.send(.meProfile(.blockTapped))
        #expect(s.ada.store.withState { $0.meProfile.confirmation } == nil)
        // Even if a block of me were asked for (no screen offers it), nothing is blocked.
        s.ada.store.send(.meProfile(.delegate(.block(s.ada.me))))
        await s.world.settle()
        #expect(s.ada.blockedList.isEmpty)
        #expect(s.ada.snapshot?.blocked.isEmpty == true)
    }

    @Test func scanningABlockedPersonsCodeIsRefusedAndSendsNothing() async {
        let s = await setUp(.stranger)
        s.ada.block(s.bob)
        await s.world.settle()
        let bobsPackets = s.world.fabric.deliveries(to: s.bob.me)
        s.ada.scanCode(of: s.bob)
        await s.world.settle()
        #expect(s.ada.store.withState { $0.friends.refusal }?.hasPrefix("You blocked") == true)
        #expect(s.ada.sent.isEmpty)
        #expect(s.world.fabric.deliveries(to: s.bob.me) == bobsPackets)
    }

    // MARK: - Relaunch and timing

    @Test func aBlockSurvivesARelaunch() async throws {
        let s = await setUp(.coMember)
        let group = try #require(s.group)
        s.ada.block(s.bob)
        await s.world.settle()
        await s.ada.relaunch()
        await s.world.settle()
        #expect(s.ada.blockedList == [s.bob.me])
        #expect(s.ada.snapshot?.blocked == [s.bob.me.bytes])
        let bobs = s.bob.post("Bob after the relaunch", to: .group(group))
        let cals = s.cal.post("Cal after the relaunch", to: .group(group))
        await s.world.settle()
        #expect(!s.ada.sees(bobs))
        #expect(s.ada.sees(cals))
        #expect(await s.ada.stores(bobs) == false)            // the decorator dropped it on arrival
        s.ada.openProfile(s.bob)
        #expect(s.ada.presentedProfile?.isBlocked == true)
    }

    /// Opening a profile starts a pull of their public log; blocking in the same moment stores
    /// nothing from it. (A reply already on the wire is `BlockingMeshTests.aReplyArrivingAfterTheBlockIsDropped`.)
    @Test func blockingRightAfterOpeningTheirProfileStoresNothingFromThatPull() async {
        let s = await setUp(.stranger)
        let post = s.bob.post("Bob in public", to: .everyone)
        await s.world.settle()
        s.ada.openProfile(s.bob)
        s.ada.tapBlockInPresentedProfile()
        await s.world.settle()
        #expect(await s.ada.stores(post) == false)
        #expect(s.ada.presentedProfile?.timeline.isEmpty == true)
        // The other side of the boundary: Cal opening Bob's profile gets it.
        s.cal.openProfile(s.bob)
        await s.world.settle()
        #expect(s.cal.presentedProfile?.timeline.map(\.text) == ["Bob in public"])
    }

    // MARK: - What blocking cannot do (asserted, so the doc's claims are checked)

    @Test func cannotDoAnotherMemberMayServeMyGroupPostsToABlockedMember() async throws {
        let s = await setUp(.coMember)
        let group = try #require(s.group)
        s.ada.block(s.bob)
        await s.world.settle()
        let mine = s.ada.post("Ada after the block", to: .group(group))
        await s.world.settle()
        #expect(!s.bob.sees(mine))
        s.ada.goOffline()
        s.bob.store.send(.feed(.refreshPulled))
        await s.world.settle()
        #expect(s.bob.sees(mine))                             // served by Cal
    }

    @Test func cannotDoAFriendOfMineMayServeMyPublicPostsToABlockedPerson() async {
        let s = await setUp(.stranger)
        await s.world.befriend(s.ada, s.cal)
        await s.world.befriend(s.bob, s.cal)
        s.ada.block(s.bob)
        await s.world.settle()
        s.ada.post("Ada in public", to: .everyone)
        await s.world.settle()
        s.bob.openProfile(s.ada)
        await s.world.settle()
        #expect(s.bob.presentedProfile?.timeline.isEmpty == true)   // I serve him nothing
        s.ada.goOffline()                                     // so Bob's pull falls back to his friends
        s.bob.openProfile(s.ada)
        await s.world.settle()
        #expect(s.bob.presentedProfile?.timeline.map(\.text) == ["Ada in public"])
    }

    @Test func cannotDoABlockedPersonKeepsWhatTheyAlreadyHold() async {
        let s = await setUp(.friend)
        let old = s.ada.post("Before the block")
        await s.world.settle()
        s.ada.block(s.bob)
        await s.world.settle()
        #expect(await s.bob.stores(old))
    }
}

// MARK: - What a person does and sees, for blocking

extension AppPhone {
    /// Open someone's profile (from the feed, a post, a comment or a member list).
    func openProfile(_ other: AppPhone) {
        if store.withState({ $0.profile != nil }) { store.send(.profile(.dismiss)) }
        store.send(.openProfile(other.me))
    }

    /// The presented profile's menu > Block > Block.
    func tapBlockInPresentedProfile() {
        store.send(.profile(.presented(.blockTapped)))
        store.send(.profile(.presented(.confirmation(.presented(.block)))))
    }

    /// Their profile > menu > Block > Block, then back.
    func block(_ other: AppPhone) {
        openProfile(other)
        tapBlockInPresentedProfile()
        store.send(.profile(.dismiss))
    }

    /// Me > Blocked people > Unblock on their row.
    func unblock(_ other: AppPhone) {
        store.send(.blocked(.unblockTapped(other.me)))
    }

    /// Me > Blocked people, top first.
    var blockedList: [IdentityHash] { store.withState { $0.blocked.rows.map(\.person) } }
}

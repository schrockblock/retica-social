import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
import SocialStore
import SocialNotify
@testable import SocialFeatures

/// The public-group scenarios (`docs/testing/public-group-scenarios.md`): whole phones (`AppWorld`)
/// with the spread limits shrunk (`shrunkSpreadLimits()`: large above 4 participants, 2 seeds, 2
/// membership seeds, forward 1), groups created, found (a profile card, an invitation, a scanned
/// code), joined, posted to, moderated and left through the screens' own actions, asserting each
/// person's feed, Groups tab, group page and profiles, and each phone's packets from the fabric.
///
/// The harness does not model (a pass says nothing about these): real hub timing and APNs, radio
/// loss and path discovery, Link timing, clock skew, the SwiftUI views, and more than a dozen phones
/// (the sizes where spreading breaks are the simulation's, `docs/testing/spread-limits.md`).
@MainActor
@Suite(.serialized) struct PublicGroupScenarios {
    static let longText = PostScenarios.longText

    static func world(_ limits: SpreadLimits = shrunkSpreadLimits()) -> AppWorld { AppWorld(limits: limits) }

    /// `owner` creates the public group `name`; each of `joiners` opens the owner's profile and taps
    /// Join on its card. Returns the group's id.
    static func publicGroup(_ name: String = "Allotment", in world: AppWorld, owner: AppPhone,
                            joiners: [AppPhone]) async -> CircleID {
        let group = owner.createPublicGroup(name)
        await world.settle()
        for phone in joiners { await phone.joinFromProfile(of: owner, group: group) }
        await world.settle()
        return group
    }

    static func nowMillis(_ world: AppWorld) -> UInt64 {
        UInt64(world.wallClock.value.timeIntervalSince1970 * 1000)
    }

    /// A record `signer` signs in `scope` now (for a forged or hand-delivered record).
    static func signed<Body: Codable & Equatable & Sendable>(_ body: Body, by phone: AppPhone, kind: RecordKind,
                                                             in scope: SocialKernel.Scope, world: AppWorld) throws -> RecordEnvelope {
        try #require(RecordEnvelope(try phone.signer.sign(body, kind: kind, scope: scope, issuedAt: nowMillis(world))))
    }

    // MARK: - Finding and joining

    @Test func aFriendJoinsFromMyProfileAndWeSeeEachOthersPosts() async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        await world.befriend(ada, bob)
        let group = ada.createPublicGroup("Allotment")
        await world.settle()
        #expect(ada.audienceChoices.contains("Allotment (public)"))

        #expect(await bob.profileGroups(of: ada) == ["Allotment"])
        #expect(bob.cardButton(group) == "Join")
        bob.tapJoinInPresentedProfile(group)
        await world.settle()
        #expect(bob.cardButton(group) == "Joined")
        #expect(bob.groupIDs == [group])
        #expect(bob.audienceChoices.contains("Allotment (public)"))
        #expect(ada.pageParticipants(group) == [ada.me, bob.me])
        #expect(ada.memberCountText(group) == "2 members")

        let adas = ada.post("Seed swap on Sunday", to: .group(group))
        let bobs = bob.postOnGroupPage(group, "I'll bring beans")
        await world.settle()
        #expect(bob.sees(adas))
        #expect(ada.sees(bobs))
        #expect(ada.groupPageTexts(group).contains("I'll bring beans"))
        // Bob's own card now shows the group on his profile too.
        #expect(await ada.profileGroups(of: bob) == ["Allotment"])
    }

    enum StrangerRoute: String, CaseIterable, Sendable, CustomTestStringConvertible {
        /// Dan sees Bob's comment on their mutual friend Cal's post and taps Bob's name.
        case commentThread
        /// Dan and Bob are in a private group of Cal's; Dan taps Bob in its member list.
        case memberList
        var testDescription: String { rawValue }
    }

    /// Loose end (d): a groupCard goes only to its author's friends; a stranger sees it by pulling
    /// the public log when the profile opens.
    @Test(arguments: StrangerRoute.allCases)
    func aStrangerJoinsThroughAMembersProfileAndTheOwnerSeesTheirPost(_ route: StrangerRoute) async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        let dan = await world.phone("Dan")
        let group = await Self.publicGroup(in: world, owner: ada, joiners: [bob])

        switch route {
        case .commentThread:
            await world.befriend(cal, bob)
            await world.befriend(cal, dan)
            let post = cal.post("Who grows tomatoes?")
            await world.settle()
            bob.comment(on: post, "Plot 9 at the Allotment")
            await world.settle()
            #expect(dan.feedItem(post)?.comments.map(\.author) == [bob.me])
            dan.openPost(post)
            dan.store.send(.feed(.detail(.presented(.authorTapped(bob.me)))))
        case .memberList:
            let privateGroup = await world.group("Book club", owner: cal, members: [bob, dan])
            dan.tapMember(bob, in: privateGroup)
        }
        await world.settle()
        #expect(dan.presentedProfile?.person == bob.me)
        #expect(dan.presentedProfile?.primaryButton == .addFriend, "a stranger")
        #expect(dan.presentedProfile?.groupCards.map(\.name) == ["Allotment"])
        dan.tapJoinInPresentedProfile(group)
        await world.settle()
        #expect(dan.groupIDs.contains(group))
        #expect(dan.cardButton(group) == "Joined")

        let dans = dan.postOnGroupPage(group, "Hello from Dan")
        await world.settle()
        #expect(ada.sees(dans))
        #expect(ada.groupPageTexts(group).contains("Hello from Dan"))
        #expect(ada.pageParticipants(group) == [ada.me, bob.me, dan.me])
        #expect(bob.sees(dans))
    }

    @Test func anInvitedFriendJoins() async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        await world.befriend(ada, bob)
        let group = ada.createPublicGroup("Allotment")
        await world.settle()

        ada.invite([bob], to: group)
        await world.settle()
        #expect(bob.invitationLines == ["Ada invited you to Allotment"])
        #expect(bob.groupIDs.isEmpty)
        bob.joinInvitation(group)
        await world.settle()
        #expect(bob.invitationLines.isEmpty)
        #expect(bob.groupIDs == [group])
        #expect(ada.pageParticipants(group) == [ada.me, bob.me])
        let post = ada.post("Welcome, Bob", to: .group(group))
        await world.settle()
        #expect(bob.sees(post))
    }

    @Test func aDeclinedInvitationLeavesNoTraceForTheSender() async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        await world.befriend(ada, bob)
        let group = ada.createPublicGroup("Allotment")
        await world.settle()
        ada.invite([bob], to: group)
        await world.settle()
        #expect(bob.invitationLines == ["Ada invited you to Allotment"])

        let deliveries = world.fabric.deliveries(to: ada.me)
        let stored = await ada.storedCount()
        bob.declineInvitation(group)
        await world.settle()
        #expect(bob.invitationLines.isEmpty)
        #expect(bob.joiningNames.isEmpty)
        #expect(world.fabric.deliveries(to: ada.me) == deliveries, "nothing reaches Ada")
        #expect(await ada.storedCount() == stored)
        #expect(ada.pageParticipants(group) == [ada.me])

        await bob.relaunch()
        await world.settle()
        #expect(bob.invitationLines.isEmpty, "the decline is remembered")
    }

    @Test func aScannedCodeJoins() async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let eve = await world.phone("Eve")     // a stranger to both, shown Bob's code in person
        let group = await Self.publicGroup(in: world, owner: ada, joiners: [bob])

        eve.scanGroupCode(of: bob, group: group)
        await world.settle()
        #expect(eve.store.withState { $0.groups.invitations.ids.elements } == [group])
        eve.joinInvitation(group)
        await world.settle()
        #expect(eve.groupIDs == [group])
        #expect(eve.memberCountText(group) == "3 members", "paging finished: no \"known\"")
        #expect(ada.pageParticipants(group) == [ada.me, bob.me, eve.me])
        let post = eve.postOnGroupPage(group, "Found you by the gate")
        await world.settle()
        #expect(ada.sees(post))
        #expect(bob.sees(post))
    }

    @Test(arguments: [false, true])
    func joinWhileTheInviterIsAsleepCompletesWhenTheyWake(acrossARelaunch: Bool) async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        await world.befriend(ada, bob)
        let group = ada.createPublicGroup("Allotment")
        await world.settle()
        ada.invite([bob], to: group)
        await world.settle()

        ada.sleep()
        bob.joinInvitation(group)
        await world.settle()
        #expect(bob.joiningNames == ["Allotment"])
        #expect(bob.groupIDs.isEmpty)
        if acrossARelaunch {
            await bob.relaunch()
            await world.settle()
            #expect(bob.joiningNames == ["Allotment"], "still joining after the relaunch")
            #expect(bob.groupIDs.isEmpty)
        }

        ada.wake()
        await world.settle()
        #expect(bob.joiningNames.isEmpty)
        #expect(bob.groupIDs == [group])
        #expect(ada.pageParticipants(group) == [ada.me, bob.me])
        let post = ada.post("Glad you made it", to: .group(group))
        await world.settle()
        #expect(bob.sees(post))
    }

    @Test func leavingRemovesTheGroupFromMyProfileOnAFriendsPhone() async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        await world.befriend(bob, cal)
        let group = await Self.publicGroup(in: world, owner: ada, joiners: [bob])
        #expect(await cal.profileGroups(of: bob) == ["Allotment"])

        bob.leaveGroup(group)
        await world.settle()
        #expect(bob.groupIDs.isEmpty)
        #expect(await cal.profileGroups(of: bob) == [])
        #expect(ada.pageParticipants(group) == [ada.me])
        let post = ada.post("After Bob left", to: .group(group))
        await world.settle()
        #expect(await bob.stores(post) == false, "nothing is sent to someone who left")
    }

    // MARK: - Bans

    /// Ada (owner) removes Bob. Cal is a member; Dan is Bob's friend, outside the group.
    @Test func aBannedMembersPostsVanishForEveryoneAndTheirNextPostIsRefused() async throws {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        let dan = await world.phone("Dan")
        await world.befriend(bob, dan)
        let group = await Self.publicGroup(in: world, owner: ada, joiners: [bob, cal])
        let before = bob.postOnGroupPage(group, "My marrows are the biggest")
        await world.settle()
        #expect(cal.sees(before))
        #expect(await dan.profileGroups(of: bob) == ["Allotment"])

        ada.ban(bob, in: group)
        await world.settle()
        for phone in [ada, cal] {
            #expect(!phone.sees(before), "\(phone.name): the post is hidden")
            #expect(!phone.groupPageTexts(group).contains("My marrows are the biggest"))
            #expect(phone.pageRemoved(group) == [bob.me])
            #expect(phone.pageParticipants(group)?.contains(bob.me) == false)
        }
        #expect(bob.groupIDs.isEmpty, "the group leaves Bob's Groups tab")
        #expect(!bob.audienceChoices.contains("Allotment (public)"))
        #expect(await dan.profileGroups(of: bob) == [], "Bob's card is retracted")

        // His next post (signed by hand: no screen offers the group any more) is refused everywhere.
        let next = try Self.signed(PostBody(text: "Still here"), by: bob, kind: .post, in: .circle(group), world: world)
        bob.store.send(.sync(.publish(next)))
        for phone in [ada, cal] { phone.store.send(.sync(.mesh(.recordReceived(next.bytes, from: bob.me)))) }
        await world.settle()
        for phone in [ada, cal] {
            #expect(await phone.stores(next.id) == false, "\(phone.name) refuses it")
            #expect(!phone.sees(next.id))
        }
    }

    /// At 3 participants (everyone is sent everything) and at 6 (above the shrunk limit: the restore
    /// is seeded, the restored person first). A restored person is not a participant when the
    /// restore is sent, so they are added to its recipients.
    @Test(arguments: [3, 6])
    func restoreBringsThemBack(participants: Int) async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        var extra: [AppPhone] = []
        for index in 0..<(participants - 3) { extra.append(await world.phone("Member \(index)")) }
        let group = await Self.publicGroup(in: world, owner: ada, joiners: [bob, cal] + extra)
        let everyone = Set(([ada, bob, cal] + extra).map(\.me))
        if participants > 4 { await world.advance(minutes: 6) }
        let before = bob.postOnGroupPage(group, "Before the ban")
        await world.settle()
        ada.ban(bob, in: group)
        await world.settle()
        if participants > 4 { await world.advance(minutes: 6) }
        #expect(!cal.sees(before))
        #expect(bob.groupIDs.isEmpty)

        ada.restore(bob, in: group)
        await world.settle()
        #expect(bob.groupIDs == [group], "the restored person hears of it at once")
        if participants > 4 { await world.advance(minutes: 6) }
        for phone in [ada, cal] + extra {
            #expect(phone.sees(before), "\(phone.name): the earlier post shows again")
            #expect(phone.pageRemoved(group) == [], "\(phone.name)")
            #expect(phone.pageParticipants(group) == everyone, "\(phone.name)")
        }
        let after = bob.postOnGroupPage(group, "Back again")
        await world.settle()
        if participants > 4 { await world.advance(minutes: 6) }
        #expect(cal.sees(after))
        #expect(ada.sees(after))
    }

    @Test func aBanFromAPlainMemberChangesNothingOnAnyPhone() async throws {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        let group = await Self.publicGroup(in: world, owner: ada, joiners: [bob, cal])
        let post = bob.postOnGroupPage(group, "Bob's post")
        await world.settle()

        // The member list offers Cal no "Remove from group"; tapping it anyway does nothing.
        cal.ban(bob, in: group)
        await world.settle()
        // A ban Cal signs by hand is refused by everyone, Cal included.
        let forged = try Self.signed(BanBody(circle: group, member: bob.me), by: cal, kind: .ban, in: .circle(group),
                                     world: world)
        cal.store.send(.sync(.publish(forged)))
        for phone in [ada, bob] { phone.store.send(.sync(.mesh(.recordReceived(forged.bytes, from: cal.me)))) }
        await world.settle()
        for phone in [ada, bob, cal] {
            #expect(await phone.stores(forged.id) == false, "\(phone.name) refuses it")
            #expect(phone.pageRemoved(group) == [], "\(phone.name)")
            #expect(phone.pageParticipants(group) == [ada.me, bob.me, cal.me], "\(phone.name)")
            #expect(phone.sees(post), "\(phone.name)")
        }
        #expect(bob.groupIDs == [group])
    }

    /// Review focus 2 and loose end (c): Dan is asleep while Ada makes Bob a moderator and Bob
    /// removes Cal; Ada then sleeps too. When Dan wakes he holds the ban before the charter that
    /// lets it count (the nudge for the charter waits on a pull); it must count once that arrives.
    @Test func aBanArrivingBeforeTheCharterThatMakesItsAuthorModeratorTakesEffectWhenItArrives() async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        let dan = await world.phone("Dan")
        let group = await Self.publicGroup(in: world, owner: ada, joiners: [bob, cal, dan])
        let cals = cal.postOnGroupPage(group, "Cal's post")
        await world.settle()
        #expect(dan.sees(cals))

        dan.sleep()
        ada.makeModerator(bob, in: group)
        await world.settle()
        ada.sleep()
        bob.ban(cal, in: group)
        await world.settle()
        #expect(bob.pageRemoved(group) == [cal.me])

        dan.wake()
        await world.settle()
        #expect(dan.pageRemoved(group) == [cal.me])
        #expect(dan.pageParticipants(group) == [ada.me, bob.me, dan.me])
        #expect(!dan.sees(cals))
        #expect(dan.syncParticipants(group) == [ada.me, bob.me, dan.me], "the sync layer agrees with the page")
    }

    /// Loose end (c): a ban counts only while its author is a moderator. Demoting Bob after he
    /// removed Cal brings Cal back on every phone, in the page and in what each phone accepts.
    @Test func aModeratorDemotedAfterBanningBringsTheMemberBackOnEveryPhone() async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        let dan = await world.phone("Dan")
        let group = await Self.publicGroup(in: world, owner: ada, joiners: [bob, cal, dan])
        ada.makeModerator(bob, in: group)
        await world.settle()
        let cals = cal.postOnGroupPage(group, "Cal's post")
        await world.settle()
        bob.ban(cal, in: group)
        await world.settle()
        #expect(!dan.sees(cals))
        #expect(cal.groupIDs.isEmpty)

        ada.makeModerator(bob, in: group, false)
        await world.settle()
        for phone in [ada, bob, dan] {
            #expect(phone.pageRemoved(group) == [], "\(phone.name)")
            #expect(phone.pageParticipants(group) == [ada.me, bob.me, cal.me, dan.me], "\(phone.name)")
            #expect(phone.syncParticipants(group) == [ada.me, bob.me, cal.me, dan.me], "\(phone.name): sync agrees")
            #expect(phone.sees(cals), "\(phone.name)")
        }
        #expect(cal.groupIDs == [group])
        let again = cal.postOnGroupPage(group, "Cal again")
        await world.settle()
        #expect(dan.sees(again))

        // Making Bob a moderator again revives his ban, on the owner's own phone too.
        ada.makeModerator(bob, in: group)
        await world.settle()
        for phone in [ada, bob, dan] {
            #expect(phone.pageRemoved(group) == [cal.me], "\(phone.name)")
            #expect(!phone.sees(cals), "\(phone.name)")
            #expect(!phone.sees(again), "\(phone.name)")
        }
        #expect(cal.groupIDs.isEmpty)
    }

    // MARK: - What cannot be joined

    @Test func aPrivateGroupCannotBeJoinedWithASelfSignedJoin() async throws {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let eve = await world.phone("Eve")
        let group = await world.group(owner: ada, members: [bob])

        let join = try Self.signed(JoinBody(circle: group), by: eve, kind: .join, in: .circle(group), world: world)
        let post = try Self.signed(PostBody(text: "Let me in"), by: eve, kind: .post, in: .circle(group), world: world)
        eve.store.send(.sync(.publish(join)))
        for phone in [ada, bob] {
            phone.store.send(.sync(.mesh(.recordReceived(join.bytes, from: eve.me))))
            phone.store.send(.sync(.mesh(.recordReceived(post.bytes, from: eve.me))))
        }
        await world.settle()
        for phone in [ada, bob] {
            #expect(await phone.stores(join.id) == false, "\(phone.name)")
            #expect(await phone.stores(post.id) == false, "\(phone.name)")
            #expect(phone.members(of: group) == [ada.me, bob.me], "\(phone.name)")
        }
        #expect(eve.groupIDs.isEmpty)
    }

    /// Cal was invited before Ada deleted the group.
    @Test func aDeletedPublicGroupRefusesNewJoins() async throws {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        await world.befriend(ada, cal)
        let group = await Self.publicGroup(in: world, owner: ada, joiners: [bob])
        ada.invite([cal], to: group)
        await world.settle()
        #expect(cal.invitationLines == ["Ada invited you to Allotment"])

        ada.deleteGroup(group)
        await world.settle()
        #expect(ada.groupIDs.isEmpty)
        #expect(bob.groupIDs.isEmpty)
        #expect(await cal.profileGroups(of: ada) == [], "the card is retracted")

        // A join signed by hand is refused.
        let join = try Self.signed(JoinBody(circle: group), by: cal, kind: .join, in: .circle(group), world: world)
        for phone in [ada, bob] { phone.store.send(.sync(.mesh(.recordReceived(join.bytes, from: cal.me)))) }
        await world.settle()
        for phone in [ada, bob] { #expect(await phone.stores(join.id) == false, "\(phone.name)") }

        // Join on the old invitation: Cal never gets in, and is not left waiting for ever.
        cal.joinInvitation(group)
        await world.settle()
        #expect(cal.groupIDs.isEmpty)
        withKnownIssue("A join to a deleted public group waits for ever: the dissolving charter is served to no one who was not a moderator (SyncFeature.reply / Authorization.mayRead), so the joiner never learns the group is gone and the Groups tab shows \"Joining…\" until the app is reinstalled.") {
            #expect(cal.joiningNames.isEmpty)
        }
    }

    // MARK: - Spread at the threshold

    /// At 4 participants (the shrunk limit) the author sends to everyone; at 5 only to 2 seeds, the
    /// rest get it by forwarding and reconciliation. Either way everyone ends up with it.
    @Test(arguments: [4, 5])
    func aPostReachesEveryoneAndTheAuthorSendsAtMostItsSeeds(participants: Int) async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        var others: [AppPhone] = []
        for index in 0..<(participants - 1) { others.append(await world.phone("Member \(index)")) }
        let group = await Self.publicGroup(in: world, owner: ada, joiners: others)
        await world.advance(minutes: 6)
        for phone in [ada] + others {
            #expect(phone.syncParticipants(group).count == participants, "\(phone.name) knows everyone")
        }

        let large = participants > 4
        let all = Set(([ada] + others).map(\.me))
        // Who must hold a post before any reconcile: the seeds, and each seed's forward target (never
        // the author, who is also whom the seed got it from). Later hops are not predicted: a phone
        // two forwarders both pick excludes whichever reached it first, which is a race, so its own
        // target is not knowable here. Those phones are covered by the check after the reconcile.
        func spread(_ post: RecordID) -> (seeds: [IdentityHash], reached: Set<IdentityHash>) {
            let seeds = Spread.seeds(record: post, kind: .post, participants: all, interested: [], me: ada.me,
                                     limits: world.limits)
            var reached = Set(seeds)
            for seed in seeds {
                reached.formUnion(Spread.forwardTargets(record: post, kind: .post, participants: all, me: seed,
                                                        excluding: [ada.me], limits: world.limits))
            }
            return (seeds, reached)
        }
        // In a large group, post until one post's forwards reach someone who was not a seed (two
        // seeds can pick each other: about 1 post in 9), so forwarding is seen to work.
        var post = ada.post("Water butts are full", to: .group(group))
        for attempt in 1..<4 where large && spread(post).reached.count == spread(post).seeds.count {
            await world.settle()
            post = ada.post("Water butts are full, again \(attempt)", to: .group(group))
        }
        await world.settle()
        #expect(world.fabric.sent(of: post, from: ada.me) == (large ? 2 : participants - 1))
        if !large {
            #expect(others.allSatisfy { $0.sees(post) }, "at the limit everyone has it at once")
        } else {
            let (seeds, reached) = spread(post)
            #expect(reached.count > seeds.count, "a forward reaches someone who was not a seed")
            for phone in others where reached.contains(phone.me) {
                #expect(phone.sees(post), "\(phone.name) has it from a seed or a forward")
            }
        }
        await world.advance(minutes: 5)
        for phone in others {
            #expect(phone.sees(post), "\(phone.name)")
            #expect(world.fabric.sent(of: post, from: phone.me) <= (large ? 1 : 0), "\(phone.name) forwards at most 1")
        }
    }

    // MARK: - Twelve phones, half asleep

    struct TwelveRun {
        var names: [String] = []
        var sees: [String: Bool] = [:]
        var sent: [String: Int] = [:]
        var author = ""
        /// How many participants the author's phone knew when she posted (above 4: a large group).
        var authorKnew = 0
    }

    static var twelveRuns: [Int: TwelveRun] = [:]

    /// Ada owns the group; eleven join from her profile; time passes (reconciling); six of the
    /// eleven sleep; Ada posts; after `wakeAfter` seconds the sleepers wake; five minutes pass.
    static func twelvePhoneRun(wakeAfter: Int) async -> TwelveRun {
        if let run = twelveRuns[wakeAfter] { return run }
        let world = Self.world()
        let ada = await world.phone("Ada")
        var others: [AppPhone] = []
        for index in 0..<11 { others.append(await world.phone("Member \(index)")) }
        let group = await publicGroup(in: world, owner: ada, joiners: others)
        await world.advance(minutes: 10)
        let sleepers = Array(others.prefix(6))
        for phone in sleepers { phone.sleep() }
        let authorKnew = ada.syncParticipants(group).count
        let post = ada.post("Plot inspections on Saturday", to: .group(group))
        await world.settle()
        if wakeAfter > 10 { await world.wait(seconds: wakeAfter - 10) }
        for phone in sleepers { phone.wake() }
        await world.advance(minutes: 5)
        var run = TwelveRun(author: ada.name, authorKnew: authorKnew)
        for phone in [ada] + others {
            run.names.append(phone.name)
            run.sees[phone.name] = phone === ada || phone.sees(post)
            run.sent[phone.name] = world.fabric.sent(of: post, from: phone.me)
        }
        twelveRuns[wakeAfter] = run
        return run
    }

    /// Sleepers wake 30 s after the post (before the outbox's 2-minute retry gap) or 3 minutes
    /// after (past it).
    nonisolated static let wakeDelays = [30, 180]

    @Test(arguments: wakeDelays)
    func twelvePhonesHalfAsleepAllHaveThePostAfterTheyWakeAndReconcile(wakeAfter: Int) async {
        let run = await Self.twelvePhoneRun(wakeAfter: wakeAfter)
        for name in run.names { #expect(run.sees[name] == true, "\(name) has the post") }
    }

    /// The guard for the run above: the author sends at most `maxSeeds` (2) packets for her post,
    /// every other phone at most its forward count (1), counting packets the hub held for sleepers.
    @Test(arguments: wakeDelays)
    func inThatRunNoPhoneSentMoreThanItsBudget(wakeAfter: Int) async {
        let run = await Self.twelvePhoneRun(wakeAfter: wakeAfter)
        // Not vacuous: the group was large on the author's phone, and the post went out.
        #expect(run.authorKnew == 12, "the author knew every participant")
        #expect((run.sent[run.author] ?? 0) > 0)
        for name in run.names {
            let budget = name == run.author ? 2 : 1
            #expect((run.sent[name] ?? 0) <= budget, "\(name) sent \(run.sent[name] ?? 0)")
        }
    }

    /// Fay is asleep when Ada posts a long post (only a nudge fits a packet); Ada then sleeps. Fay
    /// wakes and gets it from someone else.
    @Test func aLongPostThatOnlyFitsANudgeReachesASleeperThroughAThirdPhone() async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        var others: [AppPhone] = []
        for name in ["Bob", "Cal", "Dan", "Eve", "Fay"] { others.append(await world.phone(name)) }
        let fay = others[4]
        let group = await Self.publicGroup(in: world, owner: ada, joiners: others)
        await world.advance(minutes: 6)

        fay.sleep()
        let post = ada.post(Self.longText, to: .group(group))
        await world.settle()
        #expect(world.fabric.sent(of: post, from: ada.me) == 2)
        ada.sleep()
        fay.wake()
        await world.advance(minutes: 5)
        #expect(fay.sees(post))
        for phone in others where phone !== fay { #expect(phone.sees(post), "\(phone.name)") }
    }

    /// Fay joins a large group; her join reaches only two members. One who lacks it is her friend,
    /// so her post is seeded to him first: he holds it, asks her for her join, and shows it.
    @Test func aPostArrivingBeforeItsAuthorsJoinShowsOnceTheJoinIsFetched() async throws {
        var limits = shrunkSpreadLimits()
        limits.reconcileInterval = .seconds(24 * 3600)   // nothing reconciles meanwhile
        let world = Self.world(limits)
        let ada = await world.phone("Ada")
        var members: [AppPhone] = []
        for name in ["Bob", "Cal", "Dan", "Eve"] { members.append(await world.phone(name)) }
        let fay = await world.phone("Fay")
        let group = await Self.publicGroup(in: world, owner: ada, joiners: members)
        await fay.joinFromProfile(of: ada, group: group)
        await world.settle()
        #expect(fay.groupIDs == [group])
        let join = try #require(await fay.newestRecord(.join, in: .circle(group)))
        var lacking: AppPhone?
        for phone in members {
            if await phone.stores(join.id) { continue }
            lacking = phone
            break
        }
        let friend = try #require(lacking, "some member lacks Fay's join (only 2 get it)")
        await world.befriend(fay, friend)
        try #require(await friend.stores(join.id) == false)

        let post = fay.postOnGroupPage(group, "New here, plot 12")
        await world.settle()
        #expect(friend.sees(post))
        #expect(friend.pageParticipants(group)?.contains(fay.me) == true)
    }

    // MARK: - Blocking, banners

    @Test func aBlockedMembersPostsAreHiddenAndNothingIsSentToThem() async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        let group = await Self.publicGroup(in: world, owner: ada, joiners: [bob, cal])
        ada.block(bob)
        await world.settle()

        let bobs = bob.postOnGroupPage(group, "Bob's news")
        await world.settle()
        #expect(cal.sees(bobs))
        #expect(!ada.sees(bobs))
        #expect(!ada.groupPageTexts(group).contains("Bob's news"))
        let adas = ada.post("Ada's news", to: .group(group))
        await world.settle()
        #expect(cal.sees(adas))
        #expect(world.fabric.packets(of: adas, to: bob.me) == 0, "nothing is sent to Bob")
    }

    /// Ada's friend Cal and the stranger Dan post in a large group (5 participants).
    @Test func aFriendsPostInALargeGroupBannersAndAStrangersDoesNot() async throws {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let cal = await world.phone("Cal")
        let dan = await world.phone("Dan")
        let eve = await world.phone("Eve")
        let fay = await world.phone("Fay")
        await world.befriend(ada, cal)
        let group = await Self.publicGroup(in: world, owner: ada, joiners: [cal, dan, eve, fay])
        await world.advance(minutes: 6)
        let snapshot = try #require(ada.snapshot)
        #expect(snapshot.circles[group.hex]?.large == true)

        cal.postOnGroupPage(group, "Cal's courgettes")
        dan.postOnGroupPage(group, "Dan's dahlias")
        await world.settle()
        let cals = try #require(await cal.newestRecord(.post, in: .circle(group)))
        let dans = try #require(await dan.newestRecord(.post, in: .circle(group)))
        let latest = try #require(ada.snapshot)
        #expect(NotifyJudge.decide(.inline(recordJSON: cals.bytes), snapshot: latest)
                == .banner(title: "Cal posted in Allotment", body: "Cal's courgettes"))
        #expect(NotifyJudge.decide(.inline(recordJSON: dans.bytes), snapshot: latest) == .silent)
    }

    /// One private-group scenario rerun under the shrunk limits: a private group of six (above the
    /// public limit of 4) still sends every member every post, and no member pulls.
    @Test func privateGroupsBehaveExactlyAsBefore() async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        var others: [AppPhone] = []
        for index in 0..<5 { others.append(await world.phone("Member \(index)")) }
        let group = await world.group(owner: ada, members: others)
        await world.settle()
        let deliveries = world.totalDeliveries
        let pulls = world.totalPulls
        let post = ada.post("Short and sweet", to: .group(group))
        await world.settle()
        #expect(others.allSatisfy { $0.sees(post) })
        #expect(world.totalDeliveries - deliveries == 5)
        #expect(world.totalPulls - pulls == 0)
        #expect(world.fabric.sent(of: post, from: ada.me) == 5)
    }

    // MARK: - Loose ends from the build lanes

    /// Loose end (a): the group page says "N members known" while the member list is still being
    /// paged, and drops "known" once paging finishes (here, after a relaunch resumes it).
    @Test func theMemberCountSaysKnownUntilPagingFinishes() async {
        var limits = shrunkSpreadLimits()
        limits.memberPage = 2
        let world = Self.world(limits)
        let ada = await world.phone("Ada")
        var members: [AppPhone] = []
        for name in ["Bob", "Cal", "Dan", "Eve"] { members.append(await world.phone(name)) }
        let gus = await world.phone("Gus")
        let group = await Self.publicGroup(in: world, owner: ada, joiners: members)
        await world.advance(minutes: 6)

        // Ada answers Gus's first page of members, then drops off for the rest.
        world.fabric.refusePulls(to: ada.me) { $0.membersPage == true && $0.membersAfter != nil }
        await gus.joinFromProfile(of: ada, group: group)
        await world.settle()
        #expect(gus.groupIDs == [group])
        #expect(gus.memberCountText(group) == "6 members known")

        world.fabric.refusePulls(to: ada.me, when: nil)
        await gus.relaunch()
        await world.settle()
        #expect(gus.memberCountText(group) == "6 members")
    }

    /// Loose end (b): Ada's phone is asleep while Cal joins; it wakes as the app relaunches, so
    /// Cal's join arrives while the launch is still loading the store. Ada's next post must reach Cal.
    @Test func aJoinArrivingWhileTheOwnerRelaunchesStillGetsTheOwnersNextPost() async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        let group = await Self.publicGroup(in: world, owner: ada, joiners: [bob])
        #expect(await cal.profileGroups(of: bob) == ["Allotment"])

        ada.sleep()
        cal.tapJoinInPresentedProfile(group)
        await world.settle()
        #expect(cal.groupIDs == [group])

        await ada.relaunch()
        ada.wake()
        await world.settle()
        #expect(ada.pageParticipants(group) == [ada.me, bob.me, cal.me])
        #expect(ada.syncParticipants(group) == [ada.me, bob.me, cal.me], "the sync layer agrees with the page")
        let post = ada.postOnGroupPage(group, "Welcome, Cal")
        await world.settle()
        #expect(cal.sees(post))
    }
}

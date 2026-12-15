import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
@testable import SocialFeatures

@MainActor
@Suite struct GroupDetailFeatureTests {
    let me = Signer.ephemeral()
    let ada = Signer.ephemeral()
    let bea = Signer.ephemeral()

    /// Ada's group with me and Bea.
    func group() throws -> Circle {
        let (id, nonce) = CircleID.mint(owner: ada.identity)
        let book = GroupsTestKit.book([try GroupsTestKit.roster(
            ada, id, nonce: nonce, name: "Book club", members: [ada.identity, me.identity, bea.identity], revision: 1)])
        return try #require(book.circles[id])
    }

    func makeStore(_ state: GroupDetailFeature.State) -> TestStoreOf<GroupDetailFeature> {
        TestStore(initialState: state) {
            GroupDetailFeature()
        } withDependencies: { [me] in
            $0.signer = me
            $0.date.now = GroupsTestKit.now
        }
    }

    func post(_ text: String, by signer: Signer, in scope: SocialKernel.Scope, at issuedAt: UInt64) throws -> ReceivedRecord {
        try GroupsTestKit.received(try signer.sign(PostBody(text: text), kind: .post, scope: scope, issuedAt: issuedAt))
    }

    @Test func theComposerIsFixedToTheGroup() throws {
        let circle = try group()
        let state = GroupDetailFeature.State(me: me.identity, circle: circle)
        #expect(state.composer.fixedAudience == .circle(circle.id))
        #expect(state.composer.audience == .circle(circle.id))
        #expect(state.composer.audienceLabel == "Book club")
        #expect(state.memberCountText == "3 members")
    }

    @Test func aPostComposedHereIsSignedInTheGroupsScope() async throws {
        let circle = try group()
        let store = makeStore(GroupDetailFeature.State(me: me.identity, circle: circle))
        store.exhaustivity = .off
        await store.send(\.composer.binding.text, "Meeting moved to Thursday")
        await store.send(\.composer.postTapped)
        var published: RecordEnvelope?
        await store.receive({ action in
            guard case let .delegate(.publish(envelope)) = action else { return false }
            published = envelope
            return true
        })
        let envelope = try #require(published)
        #expect(envelope.kind == .post)
        #expect(envelope.scope == .circle(circle.id))
        #expect(envelope.author == me.identity)
        #expect(envelope.decode(PostBody.self)?.body.text == "Meeting moved to Thursday")
        // Shown on the page at once.
        #expect(store.state.items.map(\.id) == [envelope.id])
    }

    @Test func onlyThisGroupsPostsAreShownNewestFirst() async throws {
        let circle = try group()
        let older = try post("older", by: ada, in: .circle(circle.id), at: GroupsTestKit.nowMillis - 2_000)
        let newer = try post("newer", by: bea, in: .circle(circle.id), at: GroupsTestKit.nowMillis - 1_000)
        let elsewhere = try post("friends only", by: ada, in: .circle(FriendsCircle.id(of: ada.identity)),
                                 at: GroupsTestKit.nowMillis - 500)
        let publicPost = try post("public", by: ada, in: .publicLog(ada.identity), at: GroupsTestKit.nowMillis - 400)
        let state = GroupDetailFeature.State(me: me.identity, circle: circle, records: [older])
        #expect(state.items.map(\.text) == ["older"])
        let store = makeStore(state)
        store.exhaustivity = .off
        await store.send(.recordsStored([newer, elsewhere, publicPost]))
        #expect(store.state.items.map(\.text) == ["newer", "older"])
    }

    @Test func membersOpenAndARowOpensTheProfile() async throws {
        let circle = try group()
        let store = makeStore(GroupDetailFeature.State(me: me.identity, circle: circle, friends: [ada.identity]))
        await store.send(.membersTapped) {
            $0.members = GroupMembersFeature.State(me: me.identity, circle: circle, friends: [ada.identity])
        }
        #expect(store.state.members?.addedByLine == "You were added by \(People.shortID(ada.identity))")
        #expect(store.state.members?.isOwner == false)
        #expect(store.state.members?.orderedMembers.first == ada.identity)
        #expect(store.state.members?.orderedMembers.dropFirst().first == me.identity)
        await store.send(\.members.memberTapped, bea.identity)
        await store.receive(\.members.delegate.openProfile, bea.identity)
        await store.receive(\.delegate.openProfile, bea.identity)
    }

    @Test func anOpenPostOpensItsAuthor() async throws {
        let circle = try group()
        let record = try post("hello", by: bea, in: .circle(circle.id), at: GroupsTestKit.nowMillis - 1_000)
        let store = makeStore(GroupDetailFeature.State(me: me.identity, circle: circle, records: [record]))
        store.exhaustivity = .off
        await store.send(.postTapped(record.envelope.id))
        #expect(store.state.post?.item.id == record.envelope.id)
        #expect(store.state.post?.audienceLabel == "Book club")
        await store.send(.authorTapped(bea.identity))
        await store.receive(\.delegate.openProfile, bea.identity)
    }

    /// Card buttons (spec "Buttons"): Comment opens the page with the field focused; React (which
    /// sends `postTapped`) and the card itself open it without.
    @Test func commentTappedOpensThePostWithTheFieldFocused() async throws {
        let circle = try group()
        let record = try post("hello", by: bea, in: .circle(circle.id), at: GroupsTestKit.nowMillis - 1_000)
        let store = makeStore(GroupDetailFeature.State(me: me.identity, circle: circle, records: [record]))
        store.exhaustivity = .off
        await store.send(.commentTapped(RecordID(unchecked: Data(repeating: 7, count: RecordID.length))))
        #expect(store.state.post == nil)

        await store.send(.commentTapped(record.envelope.id))
        #expect(store.state.post?.item.id == record.envelope.id)
        #expect(store.state.post?.focusComment == true)
        #expect(store.state.post?.audienceLabel == "Book club")

        await store.send(.post(.dismiss))
        await store.send(.postTapped(record.envelope.id))
        #expect(store.state.post?.item.id == record.envelope.id)
        #expect(store.state.post?.focusComment == false)
    }

    @Test func aNewRosterUpdatesTheHeaderAndTheMemberList() async throws {
        let circle = try group()
        let store = makeStore(GroupDetailFeature.State(me: me.identity, circle: circle))
        store.exhaustivity = .off
        await store.send(.membersTapped)
        var renamed = circle
        renamed.name = "Reading group"
        renamed.members.remove(bea.identity)
        renamed.revision = 2
        await store.send(.circleChanged(renamed))
        #expect(store.state.circle == renamed)
        #expect(store.state.members?.circle == renamed)
        await store.receive(\.composer.groupsChanged)
        #expect(store.state.composer.audienceLabel == "Reading group")
    }

    // MARK: - Public groups: invitations, moderators and bans (plan 10, task 6)

    /// A public group owned by `owner` with these moderators (owner included) and these people
    /// joined; returned as my Groups state (me a participant), with `friends` as my friends.
    func publicGroup(owner: Signer, moderators: Set<IdentityHash>, joined: [Signer],
                     banned: [(by: Signer, member: IdentityHash)] = [],
                     friends: Set<IdentityHash> = []) throws -> (CircleID, GroupsFeature.State) {
        let (id, nonce) = CircleID.mint(owner: owner.identity)
        var book = GroupsTestKit.book([try GroupsTestKit.openRoster(owner, id, nonce: nonce, moderators: moderators,
                                                                    revision: 1)])
        for signer in joined { book.applyMembership(try GroupsTestKit.join(signer, id)) }
        for ban in banned { book.applyMembership(try GroupsTestKit.ban(ban.by, ban.member, in: id)) }
        return (id, GroupsFeature.State(me: me.identity, friends: friends, book: book))
    }

    func groupsStore(_ state: GroupsFeature.State) -> TestStoreOf<GroupsFeature> {
        let store = TestStore(initialState: state) { GroupsFeature() } withDependencies: { [me] in
            $0.signer = me
            $0.date.now = GroupsTestKit.now
            $0.uuid = .incrementing
        }
        store.exhaustivity = .off
        return store
    }

    func published(_ store: TestStoreOf<GroupsFeature>, count: Int) async -> [RecordEnvelope] {
        var out: [RecordEnvelope] = []
        for _ in 0..<count {
            var match: RecordEnvelope?
            await store.receive({ action in
                guard case let .delegate(.publish(envelope)) = action else { return false }
                match = envelope
                return true
            })
            if let match { out.append(match) }
        }
        return out
    }

    /// The member list as `GroupsFeature` opens it for group `id`.
    func membersState(_ id: CircleID, _ state: GroupsFeature.State) throws -> GroupMembersFeature.State {
        let circle = try #require(state.book.circles[id])
        return GroupMembersFeature.State(me: me.identity, circle: circle, friends: state.friends,
                                         participants: state.book.participants(of: id),
                                         banned: state.book.open[id]?.banned ?? [], blocked: state.blocked)
    }

    @Test func anyMemberCanInvite() throws {
        let cid = Signer.ephemeral()
        let blockedFriend = Signer.ephemeral()
        var (id, state) = try publicGroup(owner: ada, moderators: [ada.identity], joined: [me, bea],
                                          friends: [ada.identity, bea.identity, cid.identity, blockedFriend.identity])
        state.blocked = [blockedFriend.identity]
        let members = try membersState(id, state)
        #expect(!members.isModerator)
        #expect(members.canInvite)
        // Friends already in it and blocked friends are not offered.
        #expect(members.inviteCandidates == [cid.identity])
        #expect(GroupMembersFeature.State.inviteTitle == "Invite friends")

        // A private group has no Invite.
        let privateMembers = GroupMembersFeature.State(me: me.identity, circle: try group(), friends: [cid.identity])
        #expect(!privateMembers.canInvite)
    }

    @Test func invitingPublishesOneDirectRecordPerFriend() async throws {
        let cid = Signer.ephemeral()
        let dee = Signer.ephemeral()
        let stranger = Signer.ephemeral()
        var (id, state) = try publicGroup(owner: ada, moderators: [ada.identity], joined: [me, bea],
                                          friends: [ada.identity, bea.identity, cid.identity, dee.identity])
        state.blocked = [dee.identity]
        let store = groupsStore(state)
        // Bea is in it, Dee is blocked, the stranger is not my friend: only Cid is invited.
        await store.send(.invite(id, [bea.identity, cid.identity, dee.identity, stranger.identity]))
        let records = await published(store, count: 1)
        await store.skipReceivedActions(strict: false)
        let record = try #require(records.first)
        #expect(record.kind == .invite)
        #expect(record.scope == .direct(me.identity, cid.identity))
        let pointer = try #require(record.decode(GroupPointer.self)).body
        #expect(pointer.circle == id && pointer.owner == ada.identity && pointer.isValid)
        #expect(Authorization.mayWrite(record, book: CircleBook()))

        // Two friends: two records, one each.
        let both = groupsStore(GroupsFeature.State(me: me.identity, friends: [cid.identity, stranger.identity],
                                                   book: state.book))
        await both.send(.invite(id, [cid.identity, stranger.identity]))
        let two = await published(both, count: 2)
        #expect(Set(two.map(\.scope)) == [.direct(me.identity, cid.identity), .direct(me.identity, stranger.identity)])
    }

    @Test func onlyTheOwnerChangesModerators() async throws {
        // I am a moderator, not the owner.
        let (id, state) = try publicGroup(owner: ada, moderators: [ada.identity, me.identity], joined: [me, bea])
        #expect(!(try membersState(id, state)).canChangeModerator(bea.identity))
        let store = groupsStore(state)
        await store.send(.setModerator(id, bea.identity, true))
        #expect(store.state.refusal == GroupsFeature.notOwnerMessage)
        #expect(store.state.book.circles[id]?.members == [ada.identity, me.identity])

        // The owner can.
        let (mine, owned) = try publicGroup(owner: me, moderators: [me.identity], joined: [bea])
        let members = try membersState(mine, owned)
        #expect(members.canChangeModerator(bea.identity))
        #expect(!members.canChangeModerator(me.identity))
        let ownerStore = groupsStore(owned)
        await ownerStore.send(.setModerator(mine, bea.identity, true))
        let roster = try #require(await published(ownerStore, count: 1).first)
        #expect(roster.decode(RosterBody.self)?.body.members.contains(bea.identity) == true)
        #expect(roster.decode(RosterBody.self)?.body.kind == .open)
        #expect(ownerStore.state.book.circles[mine]?.members == [me.identity, bea.identity])
        await ownerStore.skipReceivedActions(strict: false)
        // And back.
        await ownerStore.send(.setModerator(mine, bea.identity, false))
        _ = await published(ownerStore, count: 1)
        #expect(ownerStore.state.book.circles[mine]?.members == [me.identity])
    }

    /// My public group with `count` moderators (me and `count - 1` made-up people); Bea has joined.
    func ownedGroupWithModerators(_ count: Int) throws -> (CircleID, GroupsFeature.State) {
        let others = Set(GroupsTestKit.people(count - 1, tag: 9))
        return try publicGroup(owner: me, moderators: others.union([me.identity]), joined: [bea])
    }

    @Test func theSixtyFourthIsAccepted() async throws {
        let (id, state) = try ownedGroupWithModerators(63)
        #expect(state.book.circles[id]?.members.count == 63)
        #expect(!(try membersState(id, state)).moderatorsFull)
        let store = groupsStore(state)
        await store.send(.setModerator(id, bea.identity, true))
        let roster = try #require(await published(store, count: 1).first)
        #expect(roster.decode(RosterBody.self)?.body.members.count == 64)
        #expect(store.state.book.circles[id]?.members.count == 64)
        #expect(store.state.refusal == nil)
    }

    @Test func theSixtyFifthModeratorIsRefused() async throws {
        let (id, state) = try ownedGroupWithModerators(64)
        #expect(state.book.circles[id]?.members.count == 64)
        let members = try membersState(id, state)
        #expect(members.moderatorsFull)
        // The member list refuses it in place with the message.
        let membersStore = TestStore(initialState: members) { GroupMembersFeature() }
        await membersStore.send(.setModerator(bea.identity, true)) {
            $0.refusal = "A group can have up to 64 moderators."
        }
        // And so does the Groups reducer, if asked directly.
        let store = groupsStore(state)
        await store.send(.setModerator(id, bea.identity, true))
        #expect(store.state.refusal == GroupsFeature.tooManyModeratorsMessage)
        #expect(store.state.book.circles[id]?.members.count == 64)
    }

    @Test func aModeratorBans() async throws {
        let (id, state) = try publicGroup(owner: ada, moderators: [ada.identity, me.identity], joined: [me, bea])
        #expect(try membersState(id, state).canRemove(bea.identity))
        let store = groupsStore(state)
        await store.send(.ban(id, bea.identity))
        let ban = try #require(await published(store, count: 1).first)
        await store.receive(\.delegate.bansChanged, [id: [bea.identity]])
        #expect(ban.kind == .ban)
        #expect(ban.decode(BanBody.self)?.body == BanBody(circle: id, member: bea.identity))
        #expect(!store.state.book.isParticipant(bea.identity, in: id))
        #expect(store.state.book.isBanned(bea.identity, in: id))
        #expect(GroupMembersFeature.State.removeFromGroupTitle == "Remove from group")
    }

    @Test func aPlainMemberSeesNoRemoveAction() async throws {
        let (id, state) = try publicGroup(owner: ada, moderators: [ada.identity], joined: [me, bea])
        let members = try membersState(id, state)
        #expect(members.orderedPlainMembers.allSatisfy { !members.canRemove($0) })
        #expect(!members.canRemove(ada.identity))
        #expect(!members.canRestore)
        let membersStore = TestStore(initialState: members) { GroupMembersFeature() }
        await membersStore.send(.banTapped(bea.identity))
        // Asked directly, the Groups reducer refuses too and publishes nothing.
        let store = TestStore(initialState: state) { GroupsFeature() } withDependencies: { [me] in
            $0.signer = me
            $0.date.now = GroupsTestKit.now
        }
        await store.send(.ban(id, bea.identity)) {
            $0.refusal = GroupsFeature.notModeratorMessage
        }
    }

    @Test func aModeratorCannotRemoveTheOwner() async throws {
        let (id, state) = try publicGroup(owner: ada, moderators: [ada.identity, me.identity], joined: [me, bea])
        #expect(!(try membersState(id, state)).canRemove(ada.identity))
        let store = TestStore(initialState: state) { GroupsFeature() } withDependencies: { [me] in
            $0.signer = me
            $0.date.now = GroupsTestKit.now
        }
        await store.send(.ban(id, ada.identity)) {
            $0.refusal = GroupsFeature.cannotRemoveOwnerMessage
        }
    }

    @Test func removingAModeratorAlsoDropsThemFromTheCharter() async throws {
        let (id, state) = try publicGroup(owner: me, moderators: [me.identity, bea.identity], joined: [bea])
        #expect(try membersState(id, state).canRemove(bea.identity))
        let store = groupsStore(state)
        await store.send(.ban(id, bea.identity))
        let records = await published(store, count: 2)
        #expect(records.map(\.kind) == [.ban, .roster])
        #expect(records.last?.decode(RosterBody.self)?.body.members == [me.identity])
        #expect(store.state.book.circles[id]?.members == [me.identity])
        #expect(store.state.book.isBanned(bea.identity, in: id))

        // Another moderator (not the owner) cannot remove a moderator.
        let cid = Signer.ephemeral()
        let (other, otherState) = try publicGroup(owner: ada, moderators: [ada.identity, me.identity, cid.identity],
                                                  joined: [me, cid])
        #expect(!(try membersState(other, otherState)).canRemove(cid.identity))
        let otherStore = groupsStore(otherState)
        await otherStore.send(.ban(other, cid.identity))
        #expect(otherStore.state.refusal == GroupsFeature.notOwnerMessage)
    }

    @Test func restoreLiftsTheBan() async throws {
        let (id, state) = try publicGroup(owner: ada, moderators: [ada.identity, me.identity], joined: [me, bea],
                                          banned: [(by: ada, member: bea.identity)])
        #expect(state.book.isBanned(bea.identity, in: id))
        let members = try membersState(id, state)
        #expect(members.canRestore)
        #expect(members.orderedBanned == [bea.identity])
        let membersStore = TestStore(initialState: members) { GroupMembersFeature() }
        await membersStore.send(.restoreTapped(bea.identity))
        await membersStore.receive(\.delegate.restore, bea.identity)

        let store = groupsStore(state)
        await store.send(.restore(id, bea.identity))
        let lift = try #require(await published(store, count: 1).first)
        #expect(lift.decode(BanBody.self)?.body == BanBody(circle: id, member: bea.identity, lifted: true))
        #expect(!store.state.book.isBanned(bea.identity, in: id))
        #expect(store.state.book.isParticipant(bea.identity, in: id))
        #expect(GroupMembersFeature.State.removedPeopleTitle == "Removed people")
        #expect(GroupMembersFeature.State.restoreTitle == "Restore")
    }

    @Test func aPublicGroupPageShowsItsKindAndParticipants() throws {
        let (id, state) = try publicGroup(owner: ada, moderators: [ada.identity], joined: [me, bea])
        let circle = try #require(state.book.circles[id])
        var page = GroupDetailFeature.State(me: me.identity, circle: circle,
                                            participants: state.book.participants(of: id))
        #expect(page.kindLine == "Public group")
        #expect(page.memberCountText == "3 members")
        page.memberPagingDone = false
        #expect(page.memberCountText == "3 members known")
        #expect(page.shareLink == nil)
        page.myContact = ContactID(publicKey: me.publicKey)
        let link = try #require(page.shareLink)
        #expect(GroupLink.parse(link.uri) == link)
        #expect(link.via.identity == me.identity)
        // A private group's page: no kind line, no code.
        var privatePage = GroupDetailFeature.State(me: me.identity, circle: try group())
        privatePage.myContact = ContactID(publicKey: me.publicKey)
        #expect(privatePage.kindLine == nil)
        #expect(privatePage.shareLink == nil)
    }

    @Test func theOwnerSeesNoAddedByLineAndCanAddOnlyFriendsNotInTheGroup() throws {
        let (id, nonce) = CircleID.mint(owner: me.identity)
        let book = GroupsTestKit.book([try GroupsTestKit.roster(
            me, id, nonce: nonce, members: [me.identity, ada.identity], revision: 1)])
        let circle = try #require(book.circles[id])
        let members = GroupMembersFeature.State(me: me.identity, circle: circle, friends: [ada.identity, bea.identity])
        #expect(members.isOwner)
        #expect(members.addedByLine == nil)
        #expect(members.addableFriends == [bea.identity])
        #expect(members.headerText == "Members (2 of 64)")
    }
}

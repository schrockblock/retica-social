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

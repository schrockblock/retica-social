import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
@testable import SocialFeatures

/// Shared by the groups lane's reducer tests.
enum GroupsTestKit {
    static let now = Date(timeIntervalSince1970: 1_764_547_200)
    static let nowMillis: UInt64 = 1_764_547_200_000

    /// The nonce `GroupsFeature` makes from the first `.incrementing` UUID (all zero bytes).
    static let firstNonce = CircleNonce(unchecked: Data(count: 16))

    /// `count` distinct made-up identities (never signers).
    static func people(_ count: Int, tag: UInt8) -> [IdentityHash] {
        (0..<count).map { i in IdentityHash(unchecked: Data([tag, UInt8(i / 256), UInt8(i % 256)] + Array(repeating: 0xAB, count: 13))) }
    }

    /// A group roster signed by `owner` for `circle` (whose id `owner` minted with `nonce`).
    static func roster(_ owner: Signer, _ circle: CircleID, nonce: CircleNonce, name: String = "Hill Street",
                       members: Set<IdentityHash>, revision: UInt64, issuedAt: UInt64 = 1_764_000_000_000)
        throws -> SignedRecord<RosterBody>
    {
        try owner.sign(RosterBody(circle: circle, kind: .group, name: name, members: members.sorted(),
                                  revision: revision, nonce: nonce),
                       kind: .roster, scope: .circle(circle), issuedAt: issuedAt + revision)
    }

    static func received<Body>(_ record: SignedRecord<Body>) throws -> ReceivedRecord {
        ReceivedRecord(try #require(RecordEnvelope(record)), receivedAt: nowMillis)
    }

    static func book(_ rosters: [SignedRecord<RosterBody>]) -> CircleBook {
        var book = CircleBook()
        for roster in rosters { book.apply(roster) }
        return book
    }
}

struct GroupCreateRefusal: Sendable, CustomTestStringConvertible {
    let label: String
    let name: String
    /// Made-up friends, all of whom are picked.
    let friendCount: Int
    /// Also pick someone who is not a friend.
    let includeNonFriend: Bool
    let message: String
    var testDescription: String { label }
}

let groupCreateRefusals: [GroupCreateRefusal] = [
    GroupCreateRefusal(label: "empty name", name: "   ", friendCount: 2, includeNonFriend: false,
                       message: GroupsFeature.invalidNameMessage),
    GroupCreateRefusal(label: "61-character name", name: String(repeating: "x", count: 61), friendCount: 2,
                       includeNonFriend: false, message: GroupsFeature.invalidNameMessage),
    GroupCreateRefusal(label: "a member who is not my friend", name: "Street", friendCount: 2, includeNonFriend: true,
                       message: GroupsFeature.notFriendMessage),
    GroupCreateRefusal(label: "65 members", name: "Street", friendCount: 64, includeNonFriend: false,
                       message: GroupsFeature.tooManyMessage),
    GroupCreateRefusal(label: "no members", name: "Street", friendCount: 0, includeNonFriend: false,
                       message: GroupsFeature.noMembersMessage),
]

@MainActor
@Suite struct GroupsFeatureTests {
    let me = Signer.ephemeral()
    let ada = Signer.ephemeral()
    let bea = Signer.ephemeral()
    let stranger = Signer.ephemeral()

    func makeStore(_ state: GroupsFeature.State) -> TestStoreOf<GroupsFeature> {
        TestStore(initialState: state) {
            GroupsFeature()
        } withDependencies: { [me] in
            $0.signer = me
            $0.date.now = GroupsTestKit.now
            $0.uuid = .incrementing
        }
    }

    /// Receives the next `delegate(.publish)` and returns its record.
    func receivePublish(_ store: TestStoreOf<GroupsFeature>) async -> RecordEnvelope? {
        var published: RecordEnvelope?
        await store.receive({ action in
            guard case let .delegate(.publish(envelope)) = action else { return false }
            published = envelope
            return true
        })
        return published
    }

    /// My group "Hill Street" with Ada and Bea, revision 1, owned by me.
    func myGroup(members extra: Set<IdentityHash>? = nil) throws -> (Circle, CircleNonce, GroupsFeature.State) {
        let (id, nonce) = CircleID.mint(owner: me.identity)
        let members = extra ?? [me.identity, ada.identity, bea.identity]
        let book = GroupsTestKit.book([try GroupsTestKit.roster(me, id, nonce: nonce, members: members, revision: 1)])
        let circle = try #require(book.circles[id])
        let state = GroupsFeature.State(me: me.identity, friends: [ada.identity, bea.identity], book: book)
        return (circle, nonce, state)
    }

    /// Ada's group "Book club" with me and Bea, revision 1, which I accepted (unless `accepted` is
    /// false: then it is pending).
    func adasGroup(accepted: Bool = true) throws -> (Circle, CircleNonce, GroupsFeature.State) {
        let (id, nonce) = CircleID.mint(owner: ada.identity)
        let book = GroupsTestKit.book([try GroupsTestKit.roster(
            ada, id, nonce: nonce, name: "Book club", members: [ada.identity, me.identity, bea.identity], revision: 1)])
        let circle = try #require(book.circles[id])
        let state = GroupsFeature.State(me: me.identity, friends: [ada.identity], book: book,
                                        accepted: accepted ? [id] : [])
        return (circle, nonce, state)
    }

    // MARK: - Create

    @Test func createPublishesARosterWithADerivedIDMeAsOwnerAndRevision1() async throws {
        let store = makeStore(GroupsFeature.State(me: me.identity, friends: [ada.identity, bea.identity]))
        let id = CircleID.derived(owner: me.identity, nonce: GroupsTestKit.firstNonce)
        let expected = Circle(id: id, kind: .group, owner: me.identity, name: "Hill Street",
                              members: [me.identity, ada.identity, bea.identity], revision: 1,
                              nonce: GroupsTestKit.firstNonce)
        await store.send(.create(name: "  Hill Street ", members: [ada.identity, bea.identity])) {
            $0.book = CircleBook(circles: [id: expected])
            $0.memberSince = [id: Dictionary(uniqueKeysWithValues: expected.members.map { ($0, GroupsTestKit.nowMillis) })]
            $0.groups = [expected]
        }
        let envelope = try #require(await receivePublish(store))
        await store.receive(\.delegate.groupsChanged, [expected])

        let record = try #require(envelope.decode(RosterBody.self))
        #expect(envelope.kind == .roster)
        #expect(envelope.author == me.identity)
        #expect(envelope.scope == .circle(id))
        #expect(record.body.circle == id)
        #expect(record.body.kind == .group)
        #expect(record.body.revision == 1)
        #expect(record.body.name == "Hill Street")
        #expect(Set(record.body.members) == [me.identity, ada.identity, bea.identity])
        #expect(record.body.idBelongs(to: me.identity))
        // A device that has never seen the circle accepts it from me.
        #expect(Authorization.mayWrite(envelope, book: CircleBook()))
    }

    @Test func createWithSixtyThreeFriendsMakesSixtyFourMembers() async throws {
        let friends = Set(GroupsTestKit.people(63, tag: 1))
        let store = makeStore(GroupsFeature.State(me: me.identity, friends: friends))
        store.exhaustivity = .off
        await store.send(.create(name: "Street", members: friends))
        let envelope = try #require(await receivePublish(store))
        #expect(envelope.decode(RosterBody.self)?.body.members.count == 64)
        #expect(store.state.groups.first?.members.count == 64)
    }

    @Test(arguments: groupCreateRefusals)
    func createRefusesWithAVisibleMessage(_ row: GroupCreateRefusal) async throws {
        let friends = Set(GroupsTestKit.people(row.friendCount, tag: 2))
        let store = makeStore(GroupsFeature.State(me: me.identity, friends: friends))
        let members = row.includeNonFriend ? friends.union([stranger.identity]) : friends
        await store.send(.create(name: row.name, members: members)) {
            $0.refusal = row.message
        }
    }

    @Test func sixtyCharacterNameIsAccepted() async throws {
        let store = makeStore(GroupsFeature.State(me: me.identity, friends: [ada.identity]))
        store.exhaustivity = .off
        await store.send(.create(name: String(repeating: "x", count: 60), members: [ada.identity]))
        #expect(store.state.refusal == nil)
        #expect(store.state.groups.first?.name.count == 60)
    }

    @Test func newGroupSheetCreatesAndCloses() async throws {
        let store = makeStore(GroupsFeature.State(me: me.identity, friends: [ada.identity]))
        await store.send(.newGroupTapped) {
            $0.newGroup = NewGroupFeature.State(friends: [ada.identity])
        }
        await store.send(.newGroup(.presented(.binding(.set(\.name, "Hill Street"))))) {
            $0.newGroup?.name = "Hill Street"
        }
        await store.send(\.newGroup.friendToggled, ada.identity) {
            $0.newGroup?.selected = [ada.identity]
        }
        // Someone not among my friends cannot be picked.
        await store.send(\.newGroup.friendToggled, stranger.identity)
        let id = CircleID.derived(owner: me.identity, nonce: GroupsTestKit.firstNonce)
        let expected = Circle(id: id, kind: .group, owner: me.identity, name: "Hill Street",
                              members: [me.identity, ada.identity], revision: 1, nonce: GroupsTestKit.firstNonce)
        await store.send(\.newGroup.createTapped)
        await store.receive(\.newGroup.delegate.create) {
            $0.newGroup = nil
            $0.book = CircleBook(circles: [id: expected])
            $0.memberSince = [id: [me.identity: GroupsTestKit.nowMillis, ada.identity: GroupsTestKit.nowMillis]]
            $0.groups = [expected]
        }
        _ = await receivePublish(store)
        await store.receive(\.delegate.groupsChanged, [expected])
    }

    @Test func newGroupSheetShowsARefusalAndStaysOpen() async throws {
        let store = makeStore(GroupsFeature.State(me: me.identity, friends: [ada.identity]))
        await store.send(.newGroupTapped) {
            $0.newGroup = NewGroupFeature.State(friends: [ada.identity])
        }
        await store.send(\.newGroup.friendToggled, ada.identity) {
            $0.newGroup?.selected = [ada.identity]
        }
        await store.send(\.newGroup.createTapped)
        await store.receive(\.newGroup.delegate.create) {
            $0.refusal = GroupsFeature.invalidNameMessage
            $0.newGroup?.error = GroupsFeature.invalidNameMessage
        }
    }

    // MARK: - Owner changes

    @Test func renameBumpsTheRevisionByOne() async throws {
        let (circle, _, state) = try myGroup()
        let store = makeStore(state)
        var renamed = circle
        renamed.name = "Elm Street"
        renamed.revision = 2
        await store.send(.rename(circle.id, to: " Elm Street ")) {
            $0.book = CircleBook(circles: [circle.id: renamed])
            $0.groups = [renamed]
        }
        let envelope = try #require(await receivePublish(store))
        await store.receive(\.delegate.groupsChanged, [renamed])
        let body = try #require(envelope.decode(RosterBody.self)).body
        #expect(body.revision == 2)
        #expect(body.name == "Elm Street")
        #expect(Set(body.members) == circle.members)
        #expect(body.nonce == circle.nonce)
    }

    @Test func addBumpsTheRevisionByOne() async throws {
        let (circle, _, base) = try myGroup(members: [me.identity, ada.identity])
        var state = base
        state.friends = [ada.identity, bea.identity]
        let store = makeStore(state)
        var added = circle
        added.members.insert(bea.identity)
        added.revision = 2
        await store.send(.add(circle.id, [bea.identity])) {
            $0.book = CircleBook(circles: [circle.id: added])
            $0.memberSince = [circle.id: [bea.identity: GroupsTestKit.nowMillis]]
            $0.groups = [added]
        }
        let envelope = try #require(await receivePublish(store))
        await store.receive(\.delegate.groupsChanged, [added])
        let body = try #require(envelope.decode(RosterBody.self)).body
        #expect(body.revision == 2)
        #expect(Set(body.members) == [me.identity, ada.identity, bea.identity])
    }

    @Test func removeBumpsTheRevisionByOne() async throws {
        let (circle, _, state) = try myGroup()
        let store = makeStore(state)
        var removed = circle
        removed.members.remove(bea.identity)
        removed.revision = 2
        await store.send(.remove(circle.id, bea.identity)) {
            $0.book = CircleBook(circles: [circle.id: removed])
            $0.groups = [removed]
        }
        let envelope = try #require(await receivePublish(store))
        await store.receive(\.delegate.groupsChanged, [removed])
        let body = try #require(envelope.decode(RosterBody.self)).body
        #expect(body.revision == 2)
        #expect(Set(body.members) == [me.identity, ada.identity])
    }

    @Test func deletePublishesAnEmptyRosterAndTheGroupDisappears() async throws {
        let (circle, _, state) = try myGroup()
        let store = makeStore(state)
        var dissolved = circle
        dissolved.members = []
        dissolved.revision = 2
        dissolved.dissolved = true
        await store.send(.delete(circle.id)) {
            $0.book = CircleBook(circles: [circle.id: dissolved])
            $0.groups = []
        }
        let envelope = try #require(await receivePublish(store))
        await store.receive(\.delegate.groupsChanged, [])
        let body = try #require(envelope.decode(RosterBody.self)).body
        #expect(body.members.isEmpty)
        #expect(body.revision == 2)
    }

    @Test func addingAThe65thMemberIsRefused() async throws {
        let sixtyTwo = Set(GroupsTestKit.people(62, tag: 3))
        let (circle, _, base) = try myGroup(members: sixtyTwo.union([me.identity, ada.identity]))
        #expect(circle.members.count == 64)
        var state = base
        state.friends = [ada.identity, bea.identity]
        let store = makeStore(state)
        await store.send(.add(circle.id, [bea.identity])) {
            $0.refusal = GroupsFeature.tooManyMessage
        }
    }

    @Test func addingSomeoneWhoIsNotMyFriendIsRefused() async throws {
        let (circle, _, state) = try myGroup()
        let store = makeStore(state)
        await store.send(.add(circle.id, [stranger.identity])) {
            $0.refusal = GroupsFeature.notFriendMessage
        }
    }

    @Test(arguments: ["", "   ", String(repeating: "y", count: 61)])
    func renamingToAnInvalidNameIsRefused(_ name: String) async throws {
        let (circle, _, state) = try myGroup()
        let store = makeStore(state)
        await store.send(.rename(circle.id, to: name)) {
            $0.refusal = GroupsFeature.invalidNameMessage
        }
    }

    enum OwnerAction: String, CaseIterable, Sendable { case rename, add, remove, delete }

    @Test(arguments: OwnerAction.allCases)
    func aNonOwnerIsRefused(_ action: OwnerAction) async throws {
        let (circle, _, base) = try adasGroup()
        var state = base
        state.friends = [ada.identity, stranger.identity]
        let store = makeStore(state)
        let sent: GroupsFeature.Action = switch action {
        case .rename: .rename(circle.id, to: "Mine now")
        case .add: .add(circle.id, [stranger.identity])
        case .remove: .remove(circle.id, bea.identity)
        case .delete: .delete(circle.id)
        }
        await store.send(sent) {
            $0.refusal = GroupsFeature.notOwnerMessage
        }
    }

    // MARK: - Leave

    @Test func leavePublishesALeaveAndHidesTheGroupAtOnce() async throws {
        let (circle, _, state) = try adasGroup()
        let store = makeStore(state)
        #expect(store.state.groups.ids == [circle.id])
        await store.send(.leave(circle.id)) {
            $0.left = [circle.id]
            $0.accepted = []
            $0.groups = []
        }
        let envelope = try #require(await receivePublish(store))
        await store.receive(\.delegate.groupsChanged, [])
        #expect(envelope.kind == .leave)
        #expect(envelope.scope == .circle(circle.id))
        #expect(envelope.decode(LeaveBody.self)?.body.circle == circle.id)
    }

    @Test func theOwnerCannotLeave() async throws {
        let (circle, _, state) = try myGroup()
        let store = makeStore(state)
        await store.send(.leave(circle.id)) {
            $0.refusal = GroupsFeature.ownerCannotLeaveMessage
        }
    }

    @Test func aLeaveArrivingAtTheOwnerProducesARosterWithoutTheLeaver() async throws {
        let (circle, _, state) = try myGroup()
        let store = makeStore(state)
        let leave = try GroupsTestKit.received(try ada.sign(
            LeaveBody(circle: circle.id), kind: .leave, scope: .circle(circle.id), issuedAt: 1_764_100_000_000))
        var after = circle
        after.members.remove(ada.identity)
        after.revision = 2
        await store.send(.recordsStored([leave])) {
            $0.book = CircleBook(circles: [circle.id: after])
            $0.groups = [after]
        }
        let envelope = try #require(await receivePublish(store))
        await store.receive(\.delegate.groupsChanged, [after])
        let body = try #require(envelope.decode(RosterBody.self)).body
        #expect(body.revision == 2)
        #expect(Set(body.members) == [me.identity, bea.identity])
        // The roster goes to the leaver too: the sync layer sends a roster to old and new members.
        #expect(Recipients.of(envelope, me: me.identity, book: state.book, friends: []).contains(ada.identity))

        // The same leave again changes nothing.
        await store.send(.recordsStored([leave]))
    }

    @Test func aLeaveArrivingAtANonOwnerPublishesNothing() async throws {
        let (circle, _, state) = try adasGroup()
        let store = makeStore(state)
        let leave = try GroupsTestKit.received(try bea.sign(
            LeaveBody(circle: circle.id), kind: .leave, scope: .circle(circle.id), issuedAt: 1_764_100_000_000))
        await store.send(.recordsStored([leave]))
    }

    @Test func aLeaveFromSomeoneNotInTheGroupIsIgnored() async throws {
        let (circle, _, state) = try myGroup()
        let store = makeStore(state)
        let leave = try GroupsTestKit.received(try stranger.sign(
            LeaveBody(circle: circle.id), kind: .leave, scope: .circle(circle.id), issuedAt: 1_764_100_000_000))
        await store.send(.recordsStored([leave]))
    }

    // MARK: - Incoming rosters

    @Test func aRosterAddingMeMakesTheGroupPendingNotMine() async throws {
        let store = makeStore(GroupsFeature.State(me: me.identity))
        let (id, nonce) = CircleID.mint(owner: ada.identity)
        let roster = try GroupsTestKit.roster(ada, id, nonce: nonce, name: "Book club",
                                              members: [ada.identity, me.identity], revision: 1)
        let book = GroupsTestKit.book([roster])
        let circle = try #require(book.circles[id])
        await store.send(.recordsStored([try GroupsTestKit.received(roster)])) {
            $0.book = book
            $0.memberSince = [id: [ada.identity: roster.issuedAt, me.identity: roster.issuedAt]]
            $0.pending = [circle]
        }
        // Not one of my groups yet: nothing handed up, so no feed scope and no audience.
        #expect(store.state.groups.isEmpty)
        #expect(store.state.pendingLine(for: circle) == "\(People.shortID(ada.identity)) added you to Book club")
        #expect(store.state.addedByLine(for: circle) == "You were added by \(People.shortID(ada.identity))")
    }

    // MARK: - Accept and decline (local, persisted)

    @Test func acceptMakesAPendingGroupMineAndRemembersIt() async throws {
        let (circle, _, state) = try adasGroup(accepted: false)
        let saved = GroupAcceptances.inMemory()
        let store = TestStore(initialState: state) {
            GroupsFeature()
        } withDependencies: { [me] in
            $0.signer = me
            $0.date.now = GroupsTestKit.now
            $0.groupAcceptances = saved
        }
        #expect(store.state.pending.ids == [circle.id])
        #expect(store.state.groups.isEmpty)
        await store.send(.acceptTapped(circle.id)) {
            $0.accepted = [circle.id]
            $0.pending = []
            $0.groups = [circle]
        }
        await store.receive(\.delegate.groupsChanged, [circle])
        #expect(saved.load() == [circle.id])
        // A relaunch loads it back: still mine, not pending.
        let relaunched = GroupsFeature.State(me: me.identity, friends: [ada.identity], book: state.book,
                                             accepted: saved.load())
        #expect(relaunched.groups.ids == [circle.id])
        #expect(relaunched.pending.isEmpty)
    }

    @Test func declinePublishesALeaveAndForgetsThePendingGroup() async throws {
        let (circle, _, state) = try adasGroup(accepted: false)
        let store = makeStore(state)
        await store.send(.declineTapped(circle.id)) {
            $0.left = [circle.id]
            $0.pending = []
        }
        let envelope = try #require(await receivePublish(store))
        #expect(envelope.kind == .leave)
        #expect(envelope.scope == .circle(circle.id))
        #expect(store.state.groups.isEmpty)
    }

    @Test func acceptOrDeclineOfAGroupThatIsNotPendingDoesNothing() async throws {
        let (circle, _, state) = try adasGroup(accepted: true)
        let store = makeStore(state)
        await store.send(.acceptTapped(circle.id))
        await store.send(.declineTapped(circle.id))
        let (mine, _, myState) = try myGroup()
        let mineStore = makeStore(myState)
        await mineStore.send(.acceptTapped(mine.id))
        await mineStore.send(.declineTapped(mine.id))
    }

    @Test func leavingAnAcceptedGroupForgetsTheAcceptance() async throws {
        let (circle, _, state) = try adasGroup(accepted: true)
        let saved = GroupAcceptances.inMemory([circle.id])
        let store = TestStore(initialState: state) {
            GroupsFeature()
        } withDependencies: { [me] in
            $0.signer = me
            $0.date.now = GroupsTestKit.now
            $0.groupAcceptances = saved
        }
        store.exhaustivity = .off
        await store.send(.leave(circle.id))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.accepted.isEmpty)
        #expect(saved.load().isEmpty)
    }

    @Test func aRosterRemovingMeMakesTheGroupDisappear() async throws {
        let (circle, nonce, state) = try adasGroup()
        let store = makeStore(state)
        let roster = try GroupsTestKit.roster(ada, circle.id, nonce: nonce, name: "Book club",
                                              members: [ada.identity, bea.identity], revision: 2)
        var after = circle
        after.members = [ada.identity, bea.identity]
        after.revision = 2
        await store.send(.recordsStored([try GroupsTestKit.received(roster)])) {
            $0.book = CircleBook(circles: [circle.id: after])
            // Dropped: my acceptance goes, so being added again asks again.
            $0.accepted = []
            $0.groups = []
        }
        await store.receive(\.delegate.groupsChanged, [])
    }

    @Test func aForgedRosterFromANonOwnerChangesNothing() async throws {
        let (circle, nonce, state) = try adasGroup()
        let store = makeStore(state)
        let forged = try GroupsTestKit.roster(bea, circle.id, nonce: nonce, name: "Bea's now",
                                              members: [bea.identity, me.identity], revision: 9)
        await store.send(.recordsStored([try GroupsTestKit.received(forged)]))
    }

    @Test func aGroupILeftComesBackOnlyWhenARosterAddsMeAgain() async throws {
        let (circle, nonce, state) = try adasGroup()
        let store = makeStore(state)
        store.exhaustivity = .off
        await store.send(.leave(circle.id))
        // Ada answers the leave: I am out.
        let without = try GroupsTestKit.roster(ada, circle.id, nonce: nonce, name: "Book club",
                                               members: [ada.identity, bea.identity], revision: 2)
        await store.send(.recordsStored([try GroupsTestKit.received(without)]))
        #expect(store.state.groups.isEmpty)
        #expect(store.state.left == [circle.id])
        // Later she adds me again.
        let again = try GroupsTestKit.roster(ada, circle.id, nonce: nonce, name: "Book club",
                                             members: [ada.identity, bea.identity, me.identity], revision: 3)
        await store.send(.recordsStored([try GroupsTestKit.received(again)]))
        #expect(store.state.left.isEmpty)
        // Added again: asked again (pending), not silently back.
        #expect(store.state.pending.ids == [circle.id])
        #expect(store.state.groups.isEmpty)
    }

    /// The known gap the groups lane recorded: a `leave` replayed (a relaunch replays every stored
    /// record in `issuedAt` order) after its author was re-added must not remove them again.
    @Test func aLeaveOlderThanTheRosterThatReAddedItsAuthorIsIgnoredByTheOwner() async throws {
        let (id, nonce) = CircleID.mint(owner: me.identity)
        let first = try GroupsTestKit.roster(me, id, nonce: nonce, members: [me.identity, ada.identity, bea.identity],
                                             revision: 1, issuedAt: 1_764_000_000_000)
        let leave = try ada.sign(LeaveBody(circle: id), kind: .leave, scope: .circle(id), issuedAt: 1_764_000_001_000)
        let without = try GroupsTestKit.roster(me, id, nonce: nonce, members: [me.identity, bea.identity],
                                               revision: 2, issuedAt: 1_764_000_002_000)
        let again = try GroupsTestKit.roster(me, id, nonce: nonce, members: [me.identity, ada.identity, bea.identity],
                                             revision: 3, issuedAt: 1_764_000_003_000)
        let replay = try [first, without, again].map(GroupsTestKit.received) + [GroupsTestKit.received(leave)]

        // All at once, as a launch replays them: Ada stays in.
        let launch = makeStore(GroupsFeature.State(me: me.identity, friends: [ada.identity, bea.identity]))
        launch.exhaustivity = .off
        await launch.send(.recordsStored(replay))
        await launch.skipReceivedActions(strict: false)
        #expect(launch.state.book.circles[id]?.revision == 3)
        #expect(launch.state.book.circles[id]?.members.contains(ada.identity) == true)

        // The old leave arriving on its own after the re-add: also ignored.
        let late = makeStore(GroupsFeature.State(me: me.identity, friends: [ada.identity, bea.identity]))
        late.exhaustivity = .off
        await late.send(.recordsStored(try [first, without, again].map(GroupsTestKit.received)))
        await late.skipReceivedActions(strict: false)
        await late.send(.recordsStored([try GroupsTestKit.received(leave)]))
        await late.skipReceivedActions(strict: false)
        #expect(late.state.book.circles[id]?.revision == 3)
        #expect(late.state.book.circles[id]?.members.contains(ada.identity) == true)

        // A leave issued after the re-add still counts.
        let fresh = try ada.sign(LeaveBody(circle: id), kind: .leave, scope: .circle(id), issuedAt: 1_764_000_004_000)
        await late.send(.recordsStored([try GroupsTestKit.received(fresh)]))
        await late.skipReceivedActions(strict: false)
        #expect(late.state.book.circles[id]?.revision == 4)
        #expect(late.state.book.circles[id]?.members.contains(ada.identity) == false)
    }

    /// The same for my own leave: replayed after I was re-added, it does not hide the group again.
    @Test func myOwnOldLeaveDoesNotHideAGroupThatAddedMeAgain() async throws {
        let (id, nonce) = CircleID.mint(owner: ada.identity)
        let first = try GroupsTestKit.roster(ada, id, nonce: nonce, members: [ada.identity, me.identity],
                                             revision: 1, issuedAt: 1_764_000_000_000)
        let mine = try me.sign(LeaveBody(circle: id), kind: .leave, scope: .circle(id), issuedAt: 1_764_000_001_000)
        let without = try GroupsTestKit.roster(ada, id, nonce: nonce, members: [ada.identity],
                                               revision: 2, issuedAt: 1_764_000_002_000)
        let again = try GroupsTestKit.roster(ada, id, nonce: nonce, members: [ada.identity, me.identity],
                                             revision: 3, issuedAt: 1_764_000_003_000)
        let store = makeStore(GroupsFeature.State(me: me.identity, friends: [ada.identity]))
        store.exhaustivity = .off
        await store.send(.recordsStored(try [first, without, again].map(GroupsTestKit.received)))
        await store.send(.recordsStored([try GroupsTestKit.received(mine)]))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.left.isEmpty)
        #expect(store.state.pending.ids == [id])
    }

    // MARK: - Group page wiring

    @Test func memberListRequestsReachTheGroupsReducer() async throws {
        let (circle, _, state) = try myGroup()
        let store = makeStore(state)
        store.exhaustivity = .off
        await store.send(.groupTapped(circle.id))
        await store.send(\.detail.membersTapped)
        await store.send(\.detail.members.removeTapped, bea.identity)
        await store.receive(\.remove)
        let envelope = try #require(await receivePublish(store))
        #expect(envelope.decode(RosterBody.self)?.body.members.contains(bea.identity) == false)
        await store.skipReceivedActions(strict: false)
        #expect(store.state.detail?.circle.members == [me.identity, ada.identity])
        #expect(store.state.detail?.members?.circle.members == [me.identity, ada.identity])
        #expect(store.state.detail?.composer.choices.last?.label == "Hill Street")
    }

    @Test func aRefusalInTheMemberListIsShownThere() async throws {
        let (circle, _, state) = try adasGroup()
        let store = makeStore(state)
        store.exhaustivity = .off
        await store.send(.groupTapped(circle.id))
        await store.send(\.detail.membersTapped)
        await store.send(\.detail.members.renameTapped, "Mine")
        await store.receive(\.rename)
        await store.receive(\.detail.refused)
        #expect(store.state.detail?.members?.refusal == GroupsFeature.notOwnerMessage)
    }

    @Test func leavingFromTheGroupPageClosesIt() async throws {
        let (circle, _, state) = try adasGroup()
        let store = makeStore(state)
        store.exhaustivity = .off
        await store.send(.groupTapped(circle.id))
        await store.send(\.detail.membersTapped)
        await store.send(\.detail.members.leaveTapped)
        await store.receive(\.leave)
        #expect(store.state.detail == nil)
        #expect(store.state.groups.isEmpty)
    }
}

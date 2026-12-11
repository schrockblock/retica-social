import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
@testable import SocialFeatures

private let meSigner = Signer.ephemeral()
private let themSigner = Signer.ephemeral()
private var me: IdentityHash { meSigner.identity }
private var them: IdentityHash { themSigner.identity }
private let now = Date(timeIntervalSince1970: 1_000)
private let nowMillis: UInt64 = 1_000_000

private func profileEnvelope(_ body: ProfileBody, at: UInt64) throws -> RecordEnvelope {
    try #require(RecordEnvelope(meSigner.sign(body, kind: .profile, scope: .publicLog(me), issuedAt: at)))
}

@MainActor
@Suite struct ProfileFeatureTests {
    func makeStore(_ state: ProfileFeature.State) -> TestStoreOf<ProfileFeature> {
        TestStore(initialState: state) {
            ProfileFeature()
        } withDependencies: {
            $0.signer = meSigner
            $0.date.now = now
        }
    }

    // MARK: - The primary button

    @Test(arguments: [
        (FriendBook.Status.none, ProfileFeature.PrimaryButton.addFriend),
        (.requestedByMe, .requested),
        (.requestedByThem, .accept),
        (.friends, .friends),
    ])
    func theButtonFollowsTheFriendship(status: FriendBook.Status, button: ProfileFeature.PrimaryButton) {
        #expect(ProfileFeature.State(person: them, me: me, status: status).primaryButton == button)
    }

    @Test(arguments: [FriendBook.Status.none, .requestedByMe, .requestedByThem, .friends])
    func myOwnProfileAlwaysOffersEdit(status: FriendBook.Status) {
        #expect(ProfileFeature.State(person: me, me: me, status: status).primaryButton == .editProfile)
    }

    @Test func aPersonWithNoProfileYetShowsTheirShortID() {
        let state = ProfileFeature.State(person: them, me: me)
        #expect(state.profile == nil)
        #expect(state.displayName == String(them.hex.prefix(8)))
    }

    // MARK: - Friendship actions go to the parent

    @Test func addFriendAsksTheParentToSendARequest() async {
        let store = makeStore(ProfileFeature.State(person: them, me: me, status: .none))
        await store.send(.addFriendTapped)
        await store.receive(\.delegate.sendRequest, them)
    }

    @Test(arguments: [FriendBook.Status.requestedByMe, .requestedByThem, .friends])
    func addFriendDoesNothingUnlessWeAreStrangers(status: FriendBook.Status) async {
        let store = makeStore(ProfileFeature.State(person: them, me: me, status: status))
        await store.send(.addFriendTapped)
    }

    @Test func acceptAsksTheParentToAccept() async {
        let store = makeStore(ProfileFeature.State(person: them, me: me, status: .requestedByThem))
        await store.send(.acceptTapped)
        await store.receive(\.delegate.accept, them)
    }

    @Test func acceptDoesNothingWithoutTheirRequest() async {
        let store = makeStore(ProfileFeature.State(person: them, me: me, status: .requestedByMe))
        await store.send(.acceptTapped)
    }

    @Test func unfriendAsksFirstThenAsksTheParent() async {
        let store = makeStore(ProfileFeature.State(person: them, me: me, status: .friends))
        let name = String(them.hex.prefix(8))
        await store.send(.unfriendTapped) {
            $0.confirmation = ProfileFeature.unfriendConfirmation(name: name)
        }
        await store.send(.confirmation(.presented(.unfriend))) {
            $0.confirmation = nil
        }
        await store.receive(\.delegate.unfriend, them)
    }

    @Test func cancellingTheUnfriendConfirmationDoesNothing() async {
        let store = makeStore(ProfileFeature.State(person: them, me: me, status: .friends))
        await store.send(.unfriendTapped) {
            $0.confirmation = ProfileFeature.unfriendConfirmation(name: String(them.hex.prefix(8)))
        }
        await store.send(.confirmation(.dismiss)) {
            $0.confirmation = nil
        }
    }

    @Test func tappingSomeoneInTheirFriendsListOpensThatProfile() async {
        let other = Signer.ephemeral().identity
        let store = makeStore(ProfileFeature.State(person: them, me: me, status: .friends, friends: [other]))
        await store.send(.friendTapped(other))
        await store.receive(\.delegate.openProfile, other)
    }

    // MARK: - Editing my profile

    @Test func editingPublishesAProfileRecordWithTheTrimmedName() async throws {
        let store = makeStore(ProfileFeature.State(
            person: me, me: me, profile: ProfileBody(displayName: "Old", bio: "old bio"), profileIssuedAt: 10))
        await store.send(.editTapped) {
            $0.isEditing = true
            $0.draftName = "Old"
            $0.draftBio = "old bio"
        }
        await store.send(.binding(.set(\.draftName, "  Ada Lovelace \n")))  {
            $0.draftName = "  Ada Lovelace \n"
        }
        await store.send(.binding(.set(\.draftBio, " Engines. "))) {
            $0.draftBio = " Engines. "
        }
        let body = ProfileBody(displayName: "Ada Lovelace", bio: "Engines.")
        let expected = try profileEnvelope(body, at: nowMillis)
        await store.send(.saveTapped) {
            $0.isEditing = false
            $0.profile = body
            $0.profileIssuedAt = nowMillis
            $0.people.add([expected])
        }
        await store.receive({ action in
            guard case let .delegate(.publish(published)) = action,
                  let record = published.decode(ProfileBody.self)
            else { return false }
            return published.id == expected.id
                && record.kind == .profile
                && record.scope == .publicLog(me)
                && record.body.displayName == "Ada Lovelace"
        })
        #expect(store.state.displayName == "Ada Lovelace")
    }

    @Test(arguments: ["", "   \n", String(repeating: "x", count: 41)])
    func anInvalidNameIsRefusedAndNothingIsPublished(name: String) async {
        let store = makeStore(ProfileFeature.State(person: me, me: me, isEditing: true, draftName: name))
        await store.send(.saveTapped) {
            $0.editError = ProfileFeature.invalidNameMessage
        }
    }

    @Test func anEditIsStampedAfterTheProfileShownEvenWhenMyClockIsBehind() async throws {
        let store = makeStore(ProfileFeature.State(
            person: me, me: me, profile: ProfileBody(displayName: "Old"), profileIssuedAt: 9_000_000,
            isEditing: true, draftName: "New"))
        let expected = try profileEnvelope(ProfileBody(displayName: "New"), at: 9_000_001)
        await store.send(.saveTapped) {
            $0.isEditing = false
            $0.profile = ProfileBody(displayName: "New")
            $0.profileIssuedAt = 9_000_001
            $0.people.add([expected])
        }
        await store.receive({ action in
            guard case let .delegate(.publish(published)) = action else { return false }
            return published.id == expected.id
        })
    }

    @Test func someoneElsesProfileCannotBeEdited() async {
        let store = makeStore(ProfileFeature.State(person: them, me: me))
        await store.send(.editTapped)
        await store.send(.saveTapped)
    }

    // MARK: - Groups on a profile (public groups, plan 10 task 5)

    /// A valid pointer to a public group owned by `owner`.
    func pointer(_ name: String, owner: IdentityHash = Signer.ephemeral().identity) -> GroupPointer {
        let (id, nonce) = CircleID.mint(owner: owner)
        return GroupPointer(circle: id, owner: owner, nonce: nonce, name: name)
    }

    func card(_ pointer: GroupPointer, by signer: Signer = themSigner, at: UInt64 = 5_000) throws -> RecordEnvelope {
        try #require(RecordEnvelope(signer.sign(pointer, kind: .groupCard, scope: .publicLog(signer.identity), issuedAt: at)))
    }

    func retract(_ target: RecordID, by signer: Signer = themSigner, at: UInt64 = 6_000) throws -> RecordEnvelope {
        try #require(RecordEnvelope(signer.sign(RetractBody(target: target), kind: .retract,
                                                scope: .publicLog(signer.identity), issuedAt: at)))
    }

    @Test func cardsAppearSortedByName() throws {
        let cards = GroupCards([try card(pointer("Zebra club")), try card(pointer("allotment")),
                                try card(pointer("Book swap"))])
        #expect(cards.pointers(of: them).map(\.name) == ["allotment", "Book swap", "Zebra club"])
        // Only theirs: nobody else's profile shows them.
        #expect(cards.pointers(of: me).isEmpty)
    }

    @Test func theNewestCardForAGroupWins() throws {
        let old = pointer("Old name")
        var renamed = old
        renamed.name = "New name"
        let cards = GroupCards([try card(old, at: 5_000), try card(renamed, at: 7_000)])
        #expect(cards.pointers(of: them) == [renamed])
    }

    @Test func aRetractedCardIsGone() throws {
        let kept = pointer("Kept")
        let gone = try card(pointer("Gone"))
        var cards = GroupCards([try card(kept), gone])
        #expect(cards.pointers(of: them).count == 2)
        cards.add([try retract(gone.id)])
        #expect(cards.pointers(of: them) == [kept])
    }

    @Test func aCardWithAMismatchedIdIsNotShown() throws {
        var forged = pointer("Forged")
        forged.circle = CircleID.random()
        #expect(!forged.isValid)
        let good = pointer("Good")
        let cards = GroupCards([try card(forged), try card(good)])
        #expect(cards.pointers(of: them) == [good])
    }

    @Test func aCardRetractedBySomeoneElseStays() throws {
        let theirs = try card(pointer("Theirs"))
        // I retract their card in my own log: only its author's retract counts.
        let cards = GroupCards([theirs, try retract(theirs.id, by: meSigner)])
        #expect(cards.pointers(of: them).map(\.name) == ["Theirs"])
    }

    @Test func aCardInSomeoneElsesLogIsNotTheirs() throws {
        // A card about them signed into my log is my card, not theirs.
        let cards = GroupCards([try card(pointer("Mine"), by: meSigner)])
        #expect(cards.pointers(of: them).isEmpty)
        #expect(cards.pointers(of: me).map(\.name) == ["Mine"])
    }

    @Test func joinFromAProfileNamesThatPersonAsVia() async throws {
        let group = pointer("Town square")
        var state = ProfileFeature.State(person: them, me: me)
        state.groupCards = [group]
        let store = makeStore(state)
        await store.send(.joinGroupTapped(group))
        await store.receive({ action in
            guard case let .delegate(.joinGroup(pointer, via)) = action else { return false }
            return pointer == group && via == them
        })
    }

    @Test func aGroupIAmInOrJoiningOffersNoJoin() async throws {
        let joined = pointer("Joined")
        let joining = pointer("Joining")
        var forged = pointer("Forged")
        forged.circle = CircleID.random()
        var state = ProfileFeature.State(person: them, me: me)
        state.groupCards = [joined, joining, forged]
        state.joinedGroups = [joined.circle]
        state.joiningGroups = [joining.circle]
        #expect(state.cardStatus(joined) == .joined)
        #expect(state.cardStatus(joining) == .joining)
        #expect(ProfileFeature.GroupCardStatus.joining.title == "Joining…")
        let store = makeStore(state)
        await store.send(.joinGroupTapped(joined))
        await store.send(.joinGroupTapped(joining))
        await store.send(.joinGroupTapped(forged))
        // A pointer not among their cards.
        await store.send(.joinGroupTapped(pointer("Elsewhere")))
    }

    @Test func aBlockedPersonsCardsAreHidden() {
        var state = ProfileFeature.State(person: them, me: me)
        state.groupCards = [pointer("Town square")]
        state.refresh(profile: nil, profileIssuedAt: nil, status: .none, friends: nil, people: People(), isBlocked: true)
        #expect(state.groupCards.isEmpty)
    }

    // MARK: - Photos (plan 11, task 4)

    func timelineItem(_ byte: UInt8, photos: [UInt8]) -> FeedItem {
        FeedItem(id: RecordID(unchecked: Data(repeating: byte, count: RecordID.length)), author: them,
                 scope: .publicLog(them), text: photos.isEmpty ? "Words" : "", sortTime: UInt64(100 - Int(byte)),
                 media: photos.map { FeedUITestKit.encoded($0).item })
    }

    /// Their timeline, newest first: photo, text, photo, photo, photo.
    func photoTimeline() -> ProfileFeature.State {
        var state = ProfileFeature.State(person: them, me: me)
        state.timeline = [
            timelineItem(1, photos: [1, 2]), timelineItem(2, photos: []), timelineItem(3, photos: [3]),
            timelineItem(4, photos: [4]), timelineItem(5, photos: [5]),
        ]
        return state
    }

    @Test func visibleTimelinePostsAreReportedWithTheNextTwoPhotoPosts() async {
        let state = photoTimeline()
        let ids = state.timeline.map(\.id)
        let store = makeStore(state)
        await store.send(.postsVisible([ids[1], ids[0]]))
        await store.receive(\.delegate.postsVisible, [ids[0], ids[2], ids[3]])
        // Only the text post on screen: nothing is asked for.
        await store.send(.postsVisible([ids[1]]))
    }

    @Test func tappingATimelinePhotoAsksForTheViewerAtThatPhoto() async {
        let state = photoTimeline()
        let ids = state.timeline.map(\.id)
        let store = makeStore(state)
        await store.send(.photoTapped(ids[0], index: 1))
        await store.receive({ action in
            guard case let .delegate(.openPhoto(post, index)) = action else { return false }
            return post == ids[0] && index == 1
        })
        // No such photo, or a text post: nothing opens.
        await store.send(.photoTapped(ids[0], index: 2))
        await store.send(.photoTapped(ids[1], index: 0))
    }

    @Test func cancellingAnEditKeepsTheProfile() async {
        let store = makeStore(ProfileFeature.State(
            person: me, me: me, profile: ProfileBody(displayName: "Ada"), isEditing: true, draftName: "Bob"))
        await store.send(.editCancelled) {
            $0.isEditing = false
        }
        #expect(store.state.profile?.displayName == "Ada")
    }
}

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

    @Test func cancellingAnEditKeepsTheProfile() async {
        let store = makeStore(ProfileFeature.State(
            person: me, me: me, profile: ProfileBody(displayName: "Ada"), isEditing: true, draftName: "Bob"))
        await store.send(.editCancelled) {
            $0.isEditing = false
        }
        #expect(store.state.profile?.displayName == "Ada")
    }
}

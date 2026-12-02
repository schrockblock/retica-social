import Foundation
import ComposableArchitecture
import SocialKernel

/// One person's profile: their name and bio, my friendship with them and its button, and their
/// friends list when I can read it. On my own profile, editing my name and bio.
///
/// Friendship actions are not performed here: they go to the parent as delegates
/// (`sendRequest`, `accept`, `unfriend`) so the one owner of the friend book applies its refusals
/// and republishes the Friends roster. The parent keeps `status`, `profile` and `friends` current
/// with `refresh`. A profile edit is signed here and handed up with `delegate(.publish)`. Block
/// (after a confirmation) and Unblock go up as `delegate(.block)` / `delegate(.unblock)`; a blocked
/// profile (`isBlocked`) shows only the name, "You blocked this person" and Unblock.
@Reducer
public struct ProfileFeature {
    @ObservableState
    public struct State: Equatable, Identifiable {
        public var person: IdentityHash
        public var me: IdentityHash
        /// nil until I hold a `profile` record of theirs ("waiting for their profile").
        public var profile: ProfileBody?
        /// The `issuedAt` of that record, so my next edit is stamped after it.
        public var profileIssuedAt: UInt64?
        public var status: FriendBook.Status
        /// Their friends list, when I hold their Friends roster (or it is mine).
        public var friends: [IdentityHash]?
        /// Names for the people shown.
        public var people: People
        public var isEditing: Bool
        public var draftName: String
        public var draftBio: String
        public var editError: String?
        /// Their posts I may see, newest first (`FeedFold.timeline`). Kept current by the app root.
        public var timeline: [FeedItem] = []
        /// I blocked them: the screen shows only their name, "You blocked this person" and Unblock.
        public var isBlocked = false
        @Presents public var confirmation: ConfirmationDialogState<Action.Confirmation>?

        public var id: IdentityHash { person }
        public var isMe: Bool { person == me }

        public init(
            person: IdentityHash,
            me: IdentityHash,
            profile: ProfileBody? = nil,
            profileIssuedAt: UInt64? = nil,
            status: FriendBook.Status = .none,
            friends: [IdentityHash]? = nil,
            people: People = People(),
            isEditing: Bool = false,
            draftName: String = "",
            draftBio: String = "",
            editError: String? = nil
        ) {
            self.person = person
            self.me = me
            self.profile = profile
            self.profileIssuedAt = profileIssuedAt
            self.status = status
            self.friends = friends
            self.people = people
            self.isEditing = isEditing
            self.draftName = draftName
            self.draftBio = draftBio
            self.editError = editError
        }

        /// The name to show: their profile's, else the first 8 hex characters of their ID.
        public var displayName: String { people.name(of: person) }

        public var primaryButton: PrimaryButton {
            if isMe { return .editProfile }
            if isBlocked { return .unblock }
            switch status {
            case .none: return .addFriend
            case .requestedByMe: return .requested
            case .requestedByThem: return .accept
            case .friends: return .friends
            }
        }

        /// What the profile's menu offers: nothing on my own profile.
        public var blockMenu: BlockMenu {
            if isMe { return .none }
            return isBlocked ? .unblock : .block
        }

        /// Replaces what the parent knows about this person. Drafts are left alone.
        public mutating func refresh(
            profile: ProfileBody?,
            profileIssuedAt: UInt64?,
            status: FriendBook.Status,
            friends: [IdentityHash]?,
            people: People,
            isBlocked: Bool = false
        ) {
            self.profile = profile
            self.profileIssuedAt = profileIssuedAt
            self.status = status
            self.friends = isBlocked ? nil : friends
            self.people = people
            self.isBlocked = isBlocked && !isMe
            if self.isBlocked {
                timeline = []
                confirmation = nil
            }
        }
    }

    /// The button under the name.
    public enum PrimaryButton: Equatable, Sendable {
        /// My own profile.
        case editProfile
        /// "Add Friend".
        case addFriend
        /// "Requested", disabled.
        case requested
        /// "Accept".
        case accept
        /// "Friends", offering Unfriend behind a confirmation.
        case friends
        /// "Unblock": I blocked them.
        case unblock
    }

    /// The profile's menu offers Block (behind a confirmation) or Unblock; never on my own.
    public enum BlockMenu: Equatable, Sendable {
        case none, block, unblock
    }

    public enum Action: BindableAction {
        case binding(BindingAction<State>)
        case addFriendTapped
        case acceptTapped
        case unfriendTapped
        case confirmation(PresentationAction<Confirmation>)
        case editTapped
        case editCancelled
        case saveTapped
        case friendTapped(IdentityHash)
        /// The menu's Block: asks first.
        case blockTapped
        /// The menu's (or the blocked screen's) Unblock.
        case unblockTapped
        case delegate(Delegate)

        public enum Confirmation: Equatable, Sendable {
            case unfriend
            case block
        }

        @CasePathable
        public enum Delegate: Equatable {
            /// Store this record and send it to its audience (my edited profile).
            case publish(RecordEnvelope)
            case sendRequest(IdentityHash)
            case accept(IdentityHash)
            case unfriend(IdentityHash)
            /// Open this person's profile.
            case openProfile(IdentityHash)
            /// Block this person (confirmed).
            case block(IdentityHash)
            case unblock(IdentityHash)
        }
    }

    public static func blockConfirmation(name: String) -> ConfirmationDialogState<Action.Confirmation> {
        ConfirmationDialogState {
            TextState("Block \(name)?")
        } actions: {
            ButtonState(role: .destructive, action: .block) { TextState("Block") }
            ButtonState(role: .cancel) { TextState("Cancel") }
        } message: {
            TextState(blockMessage)
        }
    }

    public static let blockMessage = "They won't be told. You'll stop seeing each other's posts here."
    public static let blockedLine = "You blocked this person"

    public static let invalidNameMessage = "Enter a name of 1 to 40 characters."
    public static let signingFailedMessage = "The profile could not be signed."

    public static func unfriendConfirmation(name: String) -> ConfirmationDialogState<Action.Confirmation> {
        ConfirmationDialogState {
            TextState("Unfriend \(name)?")
        } actions: {
            ButtonState(role: .destructive, action: .unfriend) { TextState("Unfriend") }
            ButtonState(role: .cancel) { TextState("Cancel") }
        } message: {
            TextState("You'll stop seeing each other's Friends posts and friends lists.")
        }
    }

    @Dependency(\.signer) var signer
    @Dependency(\.date.now) var now

    public init() {}

    public var body: some ReducerOf<Self> {
        BindingReducer()
        Reduce { state, action in
            switch action {
            case .binding:
                state.editError = nil
                return .none

            case .addFriendTapped:
                guard state.primaryButton == .addFriend else { return .none }
                return .send(.delegate(.sendRequest(state.person)))

            case .acceptTapped:
                guard state.primaryButton == .accept else { return .none }
                return .send(.delegate(.accept(state.person)))

            case .unfriendTapped:
                guard state.primaryButton == .friends else { return .none }
                state.confirmation = Self.unfriendConfirmation(name: state.displayName)
                return .none

            case .confirmation(.presented(.unfriend)):
                guard state.primaryButton == .friends else { return .none }
                return .send(.delegate(.unfriend(state.person)))

            case .confirmation(.presented(.block)):
                guard state.blockMenu == .block else { return .none }
                return .send(.delegate(.block(state.person)))

            case .confirmation:
                return .none

            case .editTapped:
                guard state.isMe else { return .none }
                state.draftName = state.profile?.displayName ?? ""
                state.draftBio = state.profile?.bio ?? ""
                state.editError = nil
                state.isEditing = true
                return .none

            case .editCancelled:
                state.isEditing = false
                state.editError = nil
                return .none

            case .saveTapped:
                guard state.isMe, state.isEditing else { return .none }
                guard let name = ProfileBody.validDisplayName(state.draftName) else {
                    state.editError = Self.invalidNameMessage
                    return .none
                }
                let bio = state.draftBio.trimmingCharacters(in: .whitespacesAndNewlines)
                let body = ProfileBody(displayName: name, bio: bio, avatarBlob: state.profile?.avatarBlob)
                // Latest `issuedAt` wins: stamp after the profile shown, even if my clock is behind.
                let nowMillis = UInt64(max(0, now.timeIntervalSince1970 * 1000))
                let issuedAt = max(nowMillis, state.profileIssuedAt.map { $0 + 1 } ?? 0)
                guard let record = try? signer.sign(body, kind: .profile, scope: .publicLog(state.me), issuedAt: issuedAt),
                      let envelope = RecordEnvelope(record)
                else {
                    state.editError = Self.signingFailedMessage
                    return .none
                }
                state.profile = body
                state.profileIssuedAt = issuedAt
                state.people.add([envelope])
                state.isEditing = false
                state.editError = nil
                return .send(.delegate(.publish(envelope)))

            case let .friendTapped(person):
                guard !state.isBlocked else { return .none }
                return .send(.delegate(.openProfile(person)))

            case .blockTapped:
                guard state.blockMenu == .block else { return .none }
                state.confirmation = Self.blockConfirmation(name: state.displayName)
                return .none

            case .unblockTapped:
                guard state.blockMenu == .unblock else { return .none }
                return .send(.delegate(.unblock(state.person)))

            case .delegate:
                return .none
            }
        }
        .ifLet(\.$confirmation, action: \.confirmation)
    }
}

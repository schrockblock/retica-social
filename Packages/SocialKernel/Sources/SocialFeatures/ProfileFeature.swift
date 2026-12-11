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
        /// The public groups on their profile, from the valid, unretracted `groupCard` records in
        /// their public log (`GroupCards.pointers(of:)`), by name. Kept current by the app root.
        public var groupCards: [GroupPointer] = []
        /// Public groups I am in (a card shows "Joined").
        public var joinedGroups: Set<CircleID> = []
        /// Public groups I started joining whose charter has not arrived (a card shows "Joining…").
        public var joiningGroups: Set<CircleID> = []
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
                groupCards = []
                confirmation = nil
            }
        }

        /// What a group card's button shows.
        public func cardStatus(_ pointer: GroupPointer) -> GroupCardStatus {
            if joinedGroups.contains(pointer.circle) { return .joined }
            if joiningGroups.contains(pointer.circle) { return .joining }
            return .join
        }
    }

    /// A group card's button: "Join", "Joined" (disabled) or "Joining…" (disabled).
    public enum GroupCardStatus: Equatable, Sendable {
        case join, joined, joining

        public var title: String {
            switch self {
            case .join: return "Join"
            case .joined: return "Joined"
            case .joining: return GroupsFeature.joiningText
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
        /// Join on one of their group cards.
        case joinGroupTapped(GroupPointer)
        /// The timeline posts on screen now (any order; the screen reports its photo posts).
        case postsVisible([RecordID])
        /// A photo in a timeline card was tapped: the post, and which of its photos.
        case photoTapped(RecordID, index: Int)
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
            /// Join this public group, fetching it from `via` (the profile's person).
            case joinGroup(GroupPointer, via: IdentityHash)
            /// The timeline's photo posts on screen, in order, then the next
            /// `MediaLimits.prefetchBelow` photo posts below them. Never empty.
            case postsVisible([RecordID])
            /// Open the photo viewer on this post at this photo.
            case openPhoto(RecordID, index: Int)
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
    @Dependency(\.mediaLimits) var mediaLimits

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

            case let .joinGroupTapped(pointer):
                guard !state.isBlocked, pointer.isValid, state.groupCards.contains(pointer),
                      state.cardStatus(pointer) == .join
                else { return .none }
                return .send(.delegate(.joinGroup(pointer, via: state.person)))

            case let .postsVisible(visible):
                guard !state.isBlocked else { return .none }
                let posts = FeedFold.photoPosts(visible: Set(visible), in: state.timeline,
                                                prefetchBelow: mediaLimits.prefetchBelow)
                return posts.isEmpty ? .none : .send(.delegate(.postsVisible(posts)))

            case let .photoTapped(post, index):
                guard !state.isBlocked, let item = state.timeline.first(where: { $0.id == post }),
                      item.media.indices.contains(index)
                else { return .none }
                return .send(.delegate(.openPhoto(post, index: index)))

            case .delegate:
                return .none
            }
        }
        .ifLet(\.$confirmation, action: \.confirmation)
    }
}

/// The public groups people show on their profiles, folded from `groupCard` records in public
/// logs and the `retract` records that take them back. Pure: the same records give the same cards.
///
/// A card counts when it is a `groupCard` in its author's own public log whose body is a valid
/// `GroupPointer` (the id derives from owner and nonce), and no `retract` by the same author in the
/// same scope names it. Per person, the newest counting card per group wins (by `issuedAt`, then id).
public struct GroupCards: Equatable, Sendable {
    /// `groupCard` records by id.
    private var cards: [RecordID: RecordEnvelope] = [:]
    /// For each retracted id, who retracted it in which scope.
    private var retracts: [RecordID: Set<RetractMark>] = [:]

    private struct RetractMark: Hashable, Sendable {
        var author: IdentityHash
        var scope: SocialKernel.Scope
    }

    public init(_ records: [RecordEnvelope] = []) {
        add(records)
    }

    /// Takes in `groupCard` and public-log `retract` records; ignores the rest. Returns true if
    /// anything new was kept.
    @discardableResult
    public mutating func add(_ records: [RecordEnvelope]) -> Bool {
        var changed = false
        for record in records {
            guard case .publicLog = record.scope else { continue }
            switch record.kind {
            case .groupCard:
                if cards[record.id] == nil {
                    cards[record.id] = record
                    changed = true
                }
            case .retract:
                guard let target = record.decode(RetractBody.self)?.body.target else { continue }
                if retracts[target, default: []].insert(RetractMark(author: record.author, scope: record.scope)).inserted {
                    changed = true
                }
            default:
                continue
            }
        }
        return changed
    }

    private func isRetracted(_ card: RecordEnvelope) -> Bool {
        retracts[card.id]?.contains(RetractMark(author: card.author, scope: card.scope)) ?? false
    }

    /// `person`'s counting card records with their pointers, newest per group.
    func live(of person: IdentityHash) -> [CircleID: (record: RecordEnvelope, pointer: GroupPointer)] {
        var newest: [CircleID: (record: RecordEnvelope, pointer: GroupPointer)] = [:]
        for card in cards.values where card.author == person && card.scope == .publicLog(person) {
            guard !isRetracted(card),
                  let pointer = card.decode(GroupPointer.self)?.body, pointer.isValid
            else { continue }
            if let current = newest[pointer.circle],
               (current.record.issuedAt, current.record.id) >= (card.issuedAt, card.id) { continue }
            newest[pointer.circle] = (card, pointer)
        }
        return newest
    }

    /// The groups on `person`'s profile, by name (ties by id).
    public func pointers(of person: IdentityHash) -> [GroupPointer] {
        live(of: person).values.map(\.pointer).sorted { a, b in
            a.name != b.name ? a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending : a.circle < b.circle
        }
    }

    /// Every counting card of `person` for group `circle` (not only the newest): what leaving
    /// must retract.
    public func cardIDs(of person: IdentityHash, circle: CircleID) -> [RecordID] {
        cards.values
            .filter { card in
                card.author == person && card.scope == .publicLog(person) && !isRetracted(card)
                    && card.decode(GroupPointer.self)?.body.circle == circle
            }
            .map(\.id)
            .sorted()
    }

    public static func == (lhs: GroupCards, rhs: GroupCards) -> Bool {
        Set(lhs.cards.keys) == Set(rhs.cards.keys) && lhs.retracts == rhs.retracts
    }
}

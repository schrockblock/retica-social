import Foundation
import ComposableArchitecture
import SocialKernel
import SocialNotify

/// One group's page: a header, a composer fixed to the group, the group's posts newest first, and
/// the member list.
///
/// The posts are a pure fold (`FeedFold.items`) over the post, comment, reaction, retract, rsvp and
/// eventEdit records in the group's scope that the parent hands down. Whatever I publish here (a
/// post, a comment, a reaction, a retract, an answer to an event) is merged into the fold at once
/// and handed up as `delegate(.publish)`.
/// Membership changes made in the member list are handled by `GroupsFeature`, which watches the
/// member list's delegate actions.
@Reducer
public struct GroupDetailFeature {
    @ObservableState
    public struct State: Equatable {
        public var me: IdentityHash
        public var circle: Circle
        public var items: IdentifiedArrayOf<FeedItem>
        /// The raw material of the fold: this group's `FeedFeature.State.foldedKinds` records.
        public var records: [RecordID: ReceivedRecord]
        public var people: People
        /// My friends, for the member list's Add.
        public var friends: Set<IdentityHash>
        public var composer: ComposerFeature.State
        @Presents public var post: PostDetailFeature.State?
        @Presents public var members: GroupMembersFeature.State?
        /// People I blocked: their posts, comments and reactions are left out of the fold. They stay
        /// in the member list (the owner removes members there).
        public var blocked: Set<IdentityHash>
        /// Words I hide: other people's posts and comments with one are left out of the page.
        public var hiddenWords: HiddenWords
        /// Who takes part: `circle.members` for a private group; for a public one, everyone joined
        /// and not banned, plus the owner (`CircleBook.participants(of:)`).
        public var participants: Set<IdentityHash>
        /// A public group's standing bans: their posts are hidden here, and the member list shows
        /// them under "Removed people".
        public var banned: Set<IdentityHash>
        /// False while a public group's member list is still being fetched in pages: the count
        /// says "known". Set by `AppFeature` from `SyncFeature.State.pagingUnfinished`.
        public var memberPagingDone = true
        /// My contact, for "Share code" (the code names me as the member to fetch from).
        public var myContact: ContactID?
        /// The question before my first answer ever where anyone may see it: in a public group, as
        /// on a Public event.
        @Presents public var publicAnswerAlert: AlertState<PublicAnswerAlert>?
        /// I said yes to that question on this device.
        @Shared(.publicEventAnswersAgreed) public var publicAnswersAgreed: Bool

        /// A public group's code with me as `via`; nil for a private group or without my contact.
        public var shareLink: GroupLink? {
            guard isPublic, let nonce = circle.nonce, let myContact else { return nil }
            return GroupLink(pointer: GroupPointer(circle: circle.id, owner: circle.owner, nonce: nonce,
                                                   name: circle.name),
                             via: myContact)
        }

        public init(me: IdentityHash, circle: Circle, records: [ReceivedRecord] = [], people: People = People(),
                    friends: Set<IdentityHash> = [], blocked: Set<IdentityHash> = [],
                    participants: Set<IdentityHash>? = nil, banned: Set<IdentityHash> = [],
                    hiddenWords: HiddenWords = HiddenWords()) {
            self.me = me
            self.circle = circle
            self.people = people
            self.friends = friends
            self.blocked = blocked
            self.participants = participants ?? circle.members
            self.banned = banned
            self.hiddenWords = hiddenWords
            self.records = [:]
            items = []
            composer = ComposerFeature.State(me: me, groups: [circle], fixedAudience: .circle(circle.id))
            post = nil
            members = nil
            merge(records)
            refold()
        }

        public var scope: SocialKernel.Scope { .circle(circle.id) }
        public var isPublic: Bool { circle.kind == .open }
        /// "Public group" on a public group's page; nil for a private one.
        public var kindLine: String? { isPublic ? GroupDetailFeature.publicGroupText : nil }
        public var memberCountText: String {
            guard isPublic else { return GroupsFeature.memberCountText(circle.members.count) }
            let text = GroupsFeature.memberCountText(participants.count)
            return memberPagingDone ? text : "\(text) known"
        }
        public var prompt: String { "Write something to \(circle.name)…" }
        public var circleNames: [CircleID: String] { [circle.id: circle.name] }
        /// This group's name when it is public (its events ask before my first answer), else none.
        public var openGroups: [CircleID: String] { isPublic ? circleNames : [:] }

        /// Opens the post's page (a card, or its React button), with the comment field focused for
        /// the Comment button. A post no longer listed opens nothing.
        mutating func openPost(_ id: RecordID, focusComment: Bool) {
            guard let item = items[id: id] else { return }
            post = PostDetailFeature.State(me: me, item: item, people: people, circleNames: circleNames,
                                           openGroups: openGroups, focusComment: focusComment)
        }

        mutating func merge(_ incoming: [ReceivedRecord]) {
            for record in incoming
            where record.envelope.scope == scope && FeedFeature.State.foldedKinds.contains(record.envelope.kind) {
                if let seen = records[record.envelope.id], seen.receivedAt <= record.receivedAt { continue }
                records[record.envelope.id] = record
            }
        }

        /// Takes out records of mine that were never stored, and whatever they did to the page.
        mutating func drop(_ ids: Set<RecordID>) {
            for id in ids { records[id] = nil }
            refold()
        }

        mutating func refold() {
            let scope = self.scope
            let hidden = blocked.union(banned)
            let folded = FeedFold.items(
                me: me,
                records: records.values
                    .filter { !hidden.contains($0.envelope.author) }
                    .map { ($0.envelope, receivedAt: $0.receivedAt) },
                canRead: { $0 == scope })
            items = IdentifiedArray(uniqueElements: FeedFold.hiding(hiddenWords, me: me, in: folded))
            guard let open = post else { return }
            if let item = items[id: open.item.id] {
                var updated = open
                updated.item = item
                updated.people = people
                updated.circleNames = circleNames
                updated.openGroups = openGroups
                post = updated
            } else {
                post = nil
            }
        }
    }

    public enum Action {
        case composer(ComposerFeature.Action)
        case post(PresentationAction<PostDetailFeature.Action>)
        case members(PresentationAction<GroupMembersFeature.Action>)
        /// Records the store took in; only this group's posts and their comments and reactions count.
        case recordsStored([ReceivedRecord])
        /// The newest roster of this group (from `GroupsFeature`).
        case circleChanged(Circle)
        /// A public group's participants or bans changed (from `GroupsFeature`).
        case membershipChanged(participants: Set<IdentityHash>, banned: Set<IdentityHash>)
        case peopleChanged(People)
        case friendsChanged(Set<IdentityHash>)
        /// A refusal from `GroupsFeature` for something asked in the member list.
        case refused(String?)
        case postTapped(RecordID)
        /// A card's Comment button: open the post's page with the comment field focused.
        case commentTapped(RecordID)
        case authorTapped(IdentityHash)
        case membersTapped
        /// "I'm going" (`going`) or "Can't go" (`cantGo`) on a card's event. Tapping my current
        /// answer takes it back. Ignored for a cancelled or ended event (`EventAnswering`). In a
        /// public group, where anyone may see the answer, my first answer ever asks first
        /// (`publicAnswerAlert`), as on a Public event; in a private group nothing is asked.
        case answerTapped(RecordID, RSVPBody.Answer)
        case publicAnswerAlert(PresentationAction<PublicAnswerAlert>)
        case delegate(Delegate)

        @CasePathable
        public enum Delegate: Equatable {
            /// A record I signed here (post, comment, reaction, retract, rsvp or eventEdit), to
            /// store and send.
            case publish(RecordEnvelope)
            case openProfile(IdentityHash)
        }
    }

    @Dependency(\.date.now) var now
    @Dependency(\.signer) var signer
    @Dependency(\.calendar) var calendar

    public static let publicGroupText = "Public group"

    public init() {}

    public var body: some ReducerOf<Self> {
        ComposableArchitecture.Scope(state: \.composer, action: \.composer) {
            ComposerFeature()
        }
        Reduce { state, action in
            switch action {
            case let .composer(.delegate(.publish(envelope))),
                 let .post(.presented(.delegate(.publish(envelope)))):
                state.merge([ReceivedRecord(envelope, receivedAt: nowMillis)])
                state.refold()
                return .send(.delegate(.publish(envelope)))

            case let .post(.presented(.delegate(.openProfile(person)))),
                 let .members(.presented(.delegate(.openProfile(person)))):
                return .send(.delegate(.openProfile(person)))

            case .composer, .post, .members:
                return .none

            case let .recordsStored(records):
                state.merge(records)
                state.refold()
                return .none

            case let .circleChanged(circle):
                guard circle.id == state.circle.id else { return .none }
                state.circle = circle
                state.members?.circle = circle
                if circle.kind != .open {
                    state.participants = circle.members
                    state.members?.participants = circle.members
                }
                return .send(.composer(.groupsChanged([circle])))

            case let .membershipChanged(participants, banned):
                state.participants = participants
                state.members?.participants = participants
                state.members?.banned = banned
                if banned != state.banned {
                    state.banned = banned
                    state.refold()
                }
                return .none

            case let .peopleChanged(people):
                state.people = people
                state.post?.people = people
                state.members?.people = people
                return .none

            case let .friendsChanged(friends):
                state.friends = friends
                state.members?.friends = friends
                return .none

            case let .refused(message):
                state.members?.refusal = message
                return .none

            case let .postTapped(id):
                state.openPost(id, focusComment: false)
                return .none

            case let .commentTapped(id):
                state.openPost(id, focusComment: true)
                return .none

            case let .authorTapped(person):
                return .send(.delegate(.openProfile(person)))

            case .membersTapped:
                state.members = GroupMembersFeature.State(
                    me: state.me, circle: state.circle, people: state.people, friends: state.friends,
                    participants: state.participants, banned: state.banned, blocked: state.blocked)
                return .none

            case let .answerTapped(post, answer):
                guard let item = state.items[id: post], item.event != nil else { return .none }
                switch EventAnswering.answer(answer, to: item, me: state.me, people: state.people,
                                             openGroups: state.openGroups, agreed: state.publicAnswersAgreed,
                                             now: now, calendar: calendar) {
                case .refused:
                    return .none
                case let .ask(alert):
                    state.publicAnswerAlert = alert
                    return .none
                case let .send(body):
                    return publishAnswer(body, in: item.scope, &state)
                }

            case let .publicAnswerAlert(.presented(.answer(post, answer))):
                state.$publicAnswersAgreed.withLock { $0 = true }
                guard let item = state.items[id: post],
                      let body = EventAnswering.confirmed(answer, to: item, now: now, calendar: calendar)
                else { return .none }
                return publishAnswer(body, in: item.scope, &state)

            case .publicAnswerAlert:
                return .none

            case .delegate:
                return .none
            }
        }
        .ifLet(\.$post, action: \.post) {
            PostDetailFeature()
        }
        .ifLet(\.$members, action: \.members) {
            GroupMembersFeature()
        }
        .ifLet(\.$publicAnswerAlert, action: \.publicAnswerAlert)
    }

    /// Signs my answer in the post's scope, keeps it in the fold at once and hands it up.
    private func publishAnswer(_ body: RSVPBody, in scope: SocialKernel.Scope,
                               _ state: inout State) -> Effect<Action> {
        guard let envelope = EventAnswering.sign(body, in: scope, signer: signer, at: nowMillis) else { return .none }
        state.merge([ReceivedRecord(envelope, receivedAt: nowMillis)])
        state.refold()
        return .send(.delegate(.publish(envelope)))
    }

    private var nowMillis: UInt64 { UInt64(max(0, now.timeIntervalSince1970 * 1000)) }
}

/// A group's member list. Each row opens that person's profile (where Add Friend lives). The owner
/// removes members, adds friends, renames and deletes; anyone else may leave. Every change is asked
/// for with a delegate action that `GroupsFeature` carries out (and may refuse, setting `refusal`).
@Reducer
public struct GroupMembersFeature {
    @ObservableState
    public struct State: Equatable {
        public var me: IdentityHash
        public var circle: Circle
        public var people: People
        public var friends: Set<IdentityHash>
        /// Why the last change asked for here was refused.
        public var refusal: String?
        /// Who takes part (`circle.members` for a private group; joined and not banned, plus the
        /// owner, for a public one).
        public var participants: Set<IdentityHash>
        /// A public group's standing bans ("Removed people").
        public var banned: Set<IdentityHash>
        /// People I blocked: never offered in the invite picker.
        public var blocked: Set<IdentityHash>

        public init(me: IdentityHash, circle: Circle, people: People = People(), friends: Set<IdentityHash> = [],
                    refusal: String? = nil, participants: Set<IdentityHash>? = nil,
                    banned: Set<IdentityHash> = [], blocked: Set<IdentityHash> = []) {
            self.me = me
            self.circle = circle
            self.people = people
            self.friends = friends
            self.refusal = refusal
            self.participants = participants ?? circle.members
            self.banned = banned
            self.blocked = blocked
        }

        public var isOwner: Bool { circle.owner == me }
        public var isPublic: Bool { circle.kind == .open }
        /// A public group's moderators are its charter's list (owner included).
        public var isModerator: Bool { isPublic && circle.members.contains(me) }

        /// A public group's moderators: the owner first, then me, then by name.
        public var orderedModerators: [IdentityHash] { ordered(circle.members) }

        /// A public group's other participants, by name (me first).
        public var orderedPlainMembers: [IdentityHash] { ordered(participants.subtracting(circle.members)) }

        /// A public group's removed (banned) people, by name.
        public var orderedBanned: [IdentityHash] { ordered(banned) }

        /// "Invite friends" shows for any participant of a public group.
        public var canInvite: Bool { isPublic && participants.contains(me) }

        /// My friends who are not in the group and not blocked, by name: the invite picker.
        public var inviteCandidates: [IdentityHash] {
            ordered(friends.subtracting(participants).subtracting(blocked).subtracting([me]))
        }

        /// Whether I see "Remove from group" (public) or "Remove" (private) on `person`'s row:
        /// in a public group a moderator may remove anyone but the owner and themself, and only the
        /// owner removes a moderator; in a private group only the owner removes, anyone but themself.
        public func canRemove(_ person: IdentityHash) -> Bool {
            guard person != me else { return false }
            guard isPublic else { return isOwner }
            guard isModerator, person != circle.owner, participants.contains(person) else { return false }
            return !circle.members.contains(person) || isOwner
        }

        /// Whether I see "Make moderator" / "Remove as moderator" on `person`'s row: the owner of a
        /// public group, on anyone else who takes part.
        public func canChangeModerator(_ person: IdentityHash) -> Bool {
            isPublic && isOwner && person != circle.owner && participants.contains(person)
        }

        /// At 64 moderators "Make moderator" is disabled with `GroupsFeature.tooManyModeratorsMessage`.
        public var moderatorsFull: Bool { circle.members.count >= CircleBook.maxMembers }

        /// Moderators see "Removed people" with Restore.
        public var canRestore: Bool { isModerator }

        public static let inviteTitle = "Invite friends"
        public static let shareCodeTitle = "Share code"
        public static let makeModeratorTitle = "Make moderator"
        public static let removeModeratorTitle = "Remove as moderator"
        public static let removeFromGroupTitle = "Remove from group"
        public static let removedPeopleTitle = "Removed people"
        public static let restoreTitle = "Restore"

        public var moderatorsHeaderText: String { "Moderators (\(circle.members.count))" }
        public var plainMembersHeaderText: String { "Members (\(participants.subtracting(circle.members).count))" }

        private func ordered(_ people: Set<IdentityHash>) -> [IdentityHash] {
            people.sorted { a, b in
                let ra = rank(a), rb = rank(b)
                if ra != rb { return ra < rb }
                let na = self.people.name(of: a), nb = self.people.name(of: b)
                return na != nb ? na.localizedCaseInsensitiveCompare(nb) == .orderedAscending : a < b
            }
        }

        /// The owner first, then me, then everyone else by name (ties by id).
        public var orderedMembers: [IdentityHash] {
            circle.members.sorted { a, b in
                let ra = rank(a), rb = rank(b)
                if ra != rb { return ra < rb }
                let na = people.name(of: a), nb = people.name(of: b)
                return na != nb ? na.localizedCaseInsensitiveCompare(nb) == .orderedAscending : a < b
            }
        }

        private func rank(_ person: IdentityHash) -> Int {
            person == circle.owner ? 0 : person == me ? 1 : 2
        }

        /// My friends not yet in the group, by name: who the owner may add.
        public var addableFriends: [IdentityHash] {
            friends.subtracting(circle.members).sorted { a, b in
                let na = people.name(of: a), nb = people.name(of: b)
                return na != nb ? na.localizedCaseInsensitiveCompare(nb) == .orderedAscending : a < b
            }
        }

        /// "You were added by <owner>", for a group I did not create.
        public var addedByLine: String? {
            isOwner ? nil : "You were added by \(people.name(of: circle.owner))"
        }

        public var headerText: String { "Members (\(circle.members.count) of \(CircleBook.maxMembers))" }
    }

    public enum Action {
        case memberTapped(IdentityHash)
        case removeTapped(IdentityHash)
        case addTapped(Set<IdentityHash>)
        case renameTapped(String)
        case deleteTapped
        case leaveTapped
        case refusalDismissed
        /// Public groups: invite these friends.
        case inviteTapped(Set<IdentityHash>)
        /// Public groups: "Remove from group" (a moderator).
        case banTapped(IdentityHash)
        /// Public groups: "Restore" in "Removed people".
        case restoreTapped(IdentityHash)
        /// Public groups: "Make moderator" (true) or "Remove as moderator" (false), the owner only.
        case setModerator(IdentityHash, Bool)
        case delegate(Delegate)

        @CasePathable
        public enum Delegate: Equatable {
            case openProfile(IdentityHash)
            case remove(IdentityHash)
            case add(Set<IdentityHash>)
            case rename(String)
            case delete
            case leave
            case invite(Set<IdentityHash>)
            case ban(IdentityHash)
            case restore(IdentityHash)
            case setModerator(IdentityHash, Bool)
        }
    }

    public init() {}

    public var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {
            case let .memberTapped(person):
                return .send(.delegate(.openProfile(person)))
            case let .removeTapped(person):
                state.refusal = nil
                return .send(.delegate(.remove(person)))
            case let .addTapped(people):
                state.refusal = nil
                return .send(.delegate(.add(people)))
            case let .renameTapped(name):
                state.refusal = nil
                return .send(.delegate(.rename(name)))
            case .deleteTapped:
                state.refusal = nil
                return .send(.delegate(.delete))
            case .leaveTapped:
                state.refusal = nil
                return .send(.delegate(.leave))
            case .refusalDismissed:
                state.refusal = nil
                return .none
            case let .inviteTapped(people):
                guard state.canInvite else { return .none }
                let chosen = people.intersection(state.inviteCandidates)
                guard !chosen.isEmpty else { return .none }
                state.refusal = nil
                return .send(.delegate(.invite(chosen)))
            case let .banTapped(person):
                guard state.canRemove(person) else { return .none }
                state.refusal = nil
                return .send(.delegate(.ban(person)))
            case let .restoreTapped(person):
                guard state.canRestore, state.banned.contains(person) else { return .none }
                state.refusal = nil
                return .send(.delegate(.restore(person)))
            case let .setModerator(person, isModerator):
                guard state.canChangeModerator(person) else { return .none }
                if isModerator, state.moderatorsFull {
                    state.refusal = GroupsFeature.tooManyModeratorsMessage
                    return .none
                }
                state.refusal = nil
                return .send(.delegate(.setModerator(person, isModerator)))
            case .delegate:
                return .none
            }
        }
    }
}

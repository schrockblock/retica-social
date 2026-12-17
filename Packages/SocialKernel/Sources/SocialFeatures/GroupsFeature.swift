import Foundation
import ComposableArchitecture
import SocialKernel
import SocialNotify

/// The Groups tab: the groups I am in, creating one from my friends, and running the ones I own.
///
/// A group is a circle of kind `.group`. Its state is folded from `roster` and `leave` records the
/// parent hands in with `recordsStored` (a `CircleBook`, so the same rule as everywhere: the id
/// names its owner, and only a higher revision from the owner applies). Every change is a signed
/// record handed up as `delegate(.publish)`; whenever my set of groups changes (one appears,
/// disappears, is renamed or changes members) the new list is handed up as
/// `delegate(.groupsChanged)` so the parent can update the feed's readable scopes and the composer.
///
/// Adapted from ReTiCAMsgr's group logic (`GroupRoster`, `GroupControlApply`): only the owner
/// changes the roster; a member leaves with a `leave` record and the owner answers with a roster
/// without them (revision + 1), which also reaches the leaver because a roster goes to the old
/// members as well as the new.
@Reducer
public struct GroupsFeature {
    @ObservableState
    public struct State: Equatable {
        public var me: IdentityHash
        /// Groups (kind `.group`, not dissolved) that list me, that I have not left, and that are
        /// mine or accepted, by name. Only these are readable in the feed and offered as audiences.
        public var groups: IdentifiedArrayOf<Circle>
        /// Groups someone else added me to that I have not accepted or declined yet, by name. Their
        /// posts are stored (the sync layer reads every circle I am in) but shown nowhere.
        public var pending: IdentifiedArrayOf<Circle>
        /// Groups I accepted. Local (`GroupAcceptances` keeps it across launches); cleared when I
        /// leave or a roster drops me, so being added again asks again.
        public var accepted: Set<CircleID>
        /// Groups I left. Hidden at once, before the owner's answering roster arrives.
        public var left: Set<CircleID>
        public var friends: Set<IdentityHash>
        public var people: People
        /// Every group roster folded so far, including groups I am no longer in.
        public var book: CircleBook
        /// For each group, when each current member was (last) added: the `issuedAt` of the roster
        /// that added them. A `leave` issued before it is an old one and counts for nothing.
        public var memberSince: [CircleID: [IdentityHash: UInt64]]
        /// Post, comment, reaction and retract records in group scopes, for the group pages.
        public var records: [RecordID: ReceivedRecord]
        /// Why the last change was refused; shown until the next change or a dismissal.
        public var refusal: String?
        /// People I blocked (set by the parent). A group one of them owns is never pending (it
        /// shows nowhere until I unblock them); a group I accepted stays, and their posts in it
        /// are hidden on its page.
        public var blocked: Set<IdentityHash> = []
        /// Words I hide (set by the parent): an invitation, or a group someone added me to, whose
        /// name has one is not shown. A code I scanned myself, and a group I am in, still are.
        public var hiddenWords = HiddenWords()
        /// Public groups I started joining whose charter has not arrived, by id. Kept across
        /// launches in `GroupAcceptances`' marks. Shown in the Groups tab as "Joining…".
        public var joining: [CircleID: Joining] = [:]
        /// Every `groupCard` (and public-log `retract`) I hold: the groups on everyone's profile,
        /// mine included (leaving retracts my card).
        public var cards = GroupCards()
        /// Invitations to public groups, shown under the pending groups as "<Sender> invited you
        /// to <Name>": folded from `invite` records addressed to me and from scanned codes. Valid
        /// pointer, sender not blocked, group not mine, not joining, not declined; newest per group.
        public var invitations: IdentifiedArrayOf<Invitation> = []
        /// `invite` records addressed to me, by id: the raw material of `invitations`.
        public var inviteRecords: [RecordID: RecordEnvelope] = [:]
        /// Group codes I scanned, by group: each an invitation from the code's member.
        public var scanned: [CircleID: Invitation] = [:]
        /// Invitations I declined (by group). Local, kept in `GroupAcceptances`' marks; nothing is sent.
        public var declined: Set<CircleID> = []
        /// My own contact (identity and key), for a public group's "Share code". Set by the parent.
        public var myContact: ContactID?
        @Presents public var newGroup: NewGroupFeature.State?
        @Presents public var detail: GroupDetailFeature.State?

        public init(me: IdentityHash, friends: Set<IdentityHash> = [], people: People = People(),
                    book: CircleBook = CircleBook(), left: Set<CircleID> = [], accepted: Set<CircleID> = []) {
            self.me = me
            self.friends = friends
            self.people = people
            self.book = book
            self.left = left
            self.accepted = accepted
            memberSince = [:]
            records = [:]
            refusal = nil
            newGroup = nil
            detail = nil
            groups = []
            pending = []
            groups = visibleGroups()
            pending = pendingGroups()
        }

        /// A private group that lists me and I have not left, or a public group I take part in
        /// (joined and not banned, or its owner).
        private func mine(_ circle: Circle) -> Bool {
            switch circle.kind {
            case .group:
                return !circle.dissolved && circle.members.contains(me) && !left.contains(circle.id)
            case .open:
                return book.isParticipant(me, in: circle.id)
            case .friends, .personal:
                return false
            }
        }

        /// Only a private group someone else added me to asks first; I join a public one myself.
        private func isPending(_ circle: Circle) -> Bool {
            circle.kind == .group && circle.owner != me && !accepted.contains(circle.id)
        }

        /// How many take part: the listed members of a private group, the participants of a public one.
        public func memberCount(of circle: Circle) -> Int {
            circle.kind == .open ? book.participants(of: circle.id).count : circle.members.count
        }

        /// Joins in progress, by name (ties by id).
        public var joiningList: [Joining] {
            joining.values.sorted { a, b in
                a.pointer.name != b.pointer.name
                    ? a.pointer.name.localizedCaseInsensitiveCompare(b.pointer.name) == .orderedAscending
                    : a.pointer.circle < b.pointer.circle
            }
        }

        /// The standing bans of every public group I hold, by group (groups without one left out).
        public var bans: [CircleID: Set<IdentityHash>] {
            var out: [CircleID: Set<IdentityHash>] = [:]
            for (id, membership) in book.open where !membership.banned.isEmpty {
                out[id] = membership.banned
            }
            return out
        }

        /// "<Sender> invited you to <Name>".
        public func invitationLine(for invitation: Invitation) -> String {
            "\(people.name(of: invitation.from)) invited you to \(invitation.pointer.name)"
        }

        /// Whether an invitation to `pointer` from `from` may show now.
        private func shows(_ pointer: GroupPointer, from: IdentityHash) -> Bool {
            let id = pointer.circle
            guard pointer.isValid, from != me, !blocked.contains(from), !declined.contains(id),
                  joining[id] == nil, !book.isParticipant(me, in: id), !book.isBanned(me, in: id)
            else { return false }
            if let known = book.circles[id], known.kind != .open || known.dissolved { return false }
            return true
        }

        /// The invitations to show: from `invite` records (newest per group) and scanned codes.
        func invitationList() -> IdentifiedArrayOf<Invitation> {
            var newest: [CircleID: (stamp: (UInt64, RecordID), invitation: Invitation)] = [:]
            for record in inviteRecords.values {
                guard let pointer = record.decode(GroupPointer.self)?.body,
                      shows(pointer, from: record.author), !hiddenWords.match(pointer.name)
                else { continue }
                let stamp = (record.issuedAt, record.id)
                if let current = newest[pointer.circle], current.stamp >= stamp { continue }
                newest[pointer.circle] = (stamp, Invitation(pointer: pointer, from: record.author))
            }
            var out = newest.mapValues(\.invitation)
            for (id, invitation) in scanned where out[id] == nil && shows(invitation.pointer, from: invitation.from) {
                out[id] = invitation
            }
            return IdentifiedArray(uniqueElements: out.values.sorted { a, b in
                a.pointer.name != b.pointer.name
                    ? a.pointer.name.localizedCaseInsensitiveCompare(b.pointer.name) == .orderedAscending
                    : a.id < b.id
            })
        }

        private static func byName(_ circles: [Circle]) -> IdentifiedArrayOf<Circle> {
            IdentifiedArray(uniqueElements: circles
                .sorted { $0.name != $1.name ? $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                                             : $0.id < $1.id })
        }

        func visibleGroups() -> IdentifiedArrayOf<Circle> {
            Self.byName(book.circles.values.filter { mine($0) && !isPending($0) })
        }

        func pendingGroups() -> IdentifiedArrayOf<Circle> {
            Self.byName(book.circles.values.filter {
                mine($0) && isPending($0) && !blocked.contains($0.owner) && !hiddenWords.match($0.name)
            })
        }

        /// "You were added by <owner>" for a group I did not create; nil for my own.
        public func addedByLine(for group: Circle) -> String? {
            group.owner == me ? nil : "You were added by \(people.name(of: group.owner))"
        }

        /// "<Owner> added you to <Group>", for a pending group.
        public func pendingLine(for group: Circle) -> String {
            "\(people.name(of: group.owner)) added you to \(group.name)"
        }

        /// Takes out records of mine that were never stored, here and on the open group page.
        mutating func drop(_ ids: Set<RecordID>) {
            for id in ids { records[id] = nil }
            detail?.drop(ids)
        }

        /// Applies `roster`; when it applies, notes when each newly listed member joined and forgets
        /// my acceptance if it drops me. Returns whether it applied.
        mutating func apply(_ roster: SignedRecord<RosterBody>) -> Bool {
            let id = roster.body.circle
            let before = book.circles[id]?.members ?? []
            guard book.apply(roster) else { return false }
            // A public group's roster lists moderators; leaves there are membership, not roster.
            guard roster.body.kind == .group else { return true }
            let after = book.circles[id]?.members ?? []
            var since = memberSince[id] ?? [:]
            for person in after.subtracting(before) { since[person] = roster.issuedAt }
            for person in before.subtracting(after) { since[person] = nil }
            memberSince[id] = since.isEmpty ? nil : since
            if before.contains(me), !after.contains(me) { accepted.remove(id) }
            return true
        }

        /// Whether `leave` was issued after its author was last added (an older one is replayed
        /// history and counts for nothing).
        func leaveCounts(_ leave: RecordEnvelope, in id: CircleID) -> Bool {
            leave.issuedAt > (memberSince[id]?[leave.author] ?? 0)
        }
    }

    /// A public group I started joining: the pointer that led me there and whom to fetch it from.
    public struct Joining: Codable, Equatable, Sendable {
        public var pointer: GroupPointer
        public var via: IdentityHash

        public init(pointer: GroupPointer, via: IdentityHash) {
            self.pointer = pointer
            self.via = via
        }
    }

    /// An invitation to a public group: from an `invite` record, or a scanned code (`from` is the
    /// code's member). Join fetches the group from `from`.
    public struct Invitation: Equatable, Identifiable, Sendable {
        public var pointer: GroupPointer
        public var from: IdentityHash
        public var id: CircleID { pointer.circle }

        public init(pointer: GroupPointer, from: IdentityHash) {
            self.pointer = pointer
            self.from = from
        }
    }

    public enum Action {
        /// Decline on an invitation: hidden here for good (a local mark); nothing is sent.
        case declineInvitationTapped(CircleID)
        /// A scanned group code: an invitation from its member.
        case linkScanned(GroupLink)
        /// Invite these friends to public group `id` (an `invite` record to each, in our direct scope).
        case invite(CircleID, Set<IdentityHash>)
        /// A moderator removes `person` from public group `id` (a `ban`).
        case ban(CircleID, IdentityHash)
        /// A moderator restores a removed person (a `ban` with `lifted`).
        case restore(CircleID, IdentityHash)
        /// The owner makes `person` a moderator, or stops them being one (a new charter revision).
        case setModerator(CircleID, IdentityHash, Bool)
        /// Create a group named `name` with these friends (I am added as its owner). A public group
        /// (`isPublic`) ignores `members`: its first charter lists only me, and my card is published.
        case create(name: String, members: Set<IdentityHash>, isPublic: Bool = false)
        /// Join a public group from a profile card, an invitation or a scanned code, fetching it
        /// from `via`. Ignored for an invalid pointer, a group I am in and one I am banned from.
        case joinTapped(GroupPointer, via: IdentityHash)
        /// After a relaunch (once the sync layer's book is loaded): the joins still in progress.
        case joiningRestored([Joining])
        /// `peer` became reachable: joins waiting on them pull again.
        case peerReachable(IdentityHash)
        case rename(CircleID, to: String)
        case add(CircleID, Set<IdentityHash>)
        case remove(CircleID, IdentityHash)
        /// The owner deletes the group for everyone: an empty roster.
        case delete(CircleID)
        /// A member (not the owner) leaves: a `leave` record, and the group is hidden at once.
        case leave(CircleID)
        /// Accept on a pending group: it joins my groups (local only).
        case acceptTapped(CircleID)
        /// Decline on a pending group: the same `leave` record as Leave.
        case declineTapped(CircleID)
        /// Records the store took in, with when they were received.
        case recordsStored([ReceivedRecord])
        case friendsChanged(Set<IdentityHash>)
        case peopleChanged(People)
        /// The people I blocked now.
        case blockedChanged(Set<IdentityHash>)
        /// The words I hide now (from the parent).
        case hiddenWordsChanged(HiddenWords)
        case newGroupTapped
        case groupTapped(CircleID)
        case refusalDismissed
        case newGroup(PresentationAction<NewGroupFeature.Action>)
        case detail(PresentationAction<GroupDetailFeature.Action>)
        case delegate(Delegate)

        @CasePathable
        public enum Delegate: Equatable {
            /// A signed `roster`, `leave` or (from a group page) post-side record, to store and send.
            case publish(RecordEnvelope)
            /// My groups, after any change to the set or to one of them.
            case groupsChanged([Circle])
            case openProfile(IdentityHash)
            /// I started joining this public group (the sync layer then finds its nudges plausible).
            case joinStarted(CircleID)
            /// Fetch `scope` from this person (a public group's charter, bans and recent posts).
            case pull(SocialKernel.Scope, from: IdentityHash)
            /// The standing bans of the public groups I hold changed (the feed hides their posts).
            case bansChanged([CircleID: Set<IdentityHash>])
        }
    }

    /// "Joining…", shown while a join waits for the group's charter.
    public static let joiningText = "Joining…"
    public static let tooManyModeratorsMessage = "A group can have up to \(CircleBook.maxMembers) moderators."
    public static let notModeratorMessage = "Only the group's moderators can do that."
    public static let cannotRemoveOwnerMessage = "The group's admin can't be removed."

    public static let nameLimit = 60
    public static let invalidNameMessage = "Give the group a name of 1 to 60 characters."
    public static let notOwnerMessage = "Only the group's admin can do that."
    public static let tooManyMessage = "A group can have at most \(CircleBook.maxMembers) members, you included."
    public static let notFriendMessage = "You can add only your friends."
    public static let noMembersMessage = "Pick at least one friend."
    public static let ownerCannotLeaveMessage = "You run this group. Delete it instead of leaving."
    public static let notMemberMessage = "That person is not in the group."
    public static let unknownGroupMessage = "That group is no longer available."
    public static let signingFailedMessage = "That could not be signed."

    /// The trimmed name if it is 1 to 60 characters, else nil.
    public static func validName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...nameLimit).contains(trimmed.count) else { return nil }
        return trimmed
    }

    public static func memberCountText(_ count: Int) -> String {
        count == 1 ? "1 member" : "\(count) members"
    }

    @Dependency(\.signer) var signer
    @Dependency(\.date.now) var now
    @Dependency(\.uuid) var uuid
    @Dependency(\.groupAcceptances) var groupAcceptances

    public init() {}

    public var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {
            case let .create(name, members, isPublic):
                return create(&state, name: name, members: members, isPublic: isPublic)

            case let .joinTapped(pointer, via):
                return join(&state, pointer, via: via)

            case let .joiningRestored(entries):
                let before = state.groups
                var effects: [Effect<Action>] = []
                for entry in entries where entry.pointer.isValid && state.joining[entry.pointer.circle] == nil {
                    state.joining[entry.pointer.circle] = entry
                }
                for entry in state.joiningList where state.book.circles[entry.pointer.circle] == nil {
                    effects.append(.send(.delegate(.joinStarted(entry.pointer.circle))))
                    effects.append(.send(.delegate(.pull(.circle(entry.pointer.circle), from: entry.via))))
                }
                effects.append(resolveJoining(&state))
                effects.append(refresh(&state, before: before))
                return .concatenate(effects)

            case let .peerReachable(peer):
                let waiting = state.joiningList.filter { $0.via == peer && state.book.circles[$0.pointer.circle] == nil }
                return .concatenate(waiting.map { .send(.delegate(.pull(.circle($0.pointer.circle), from: peer))) })

            case let .declineInvitationTapped(id):
                guard state.invitations[id: id] != nil else { return .none }
                state.declined.insert(id)
                state.scanned[id] = nil
                state.invitations = state.invitationList()
                return saveMarks(state)

            case let .linkScanned(link):
                guard link.pointer.isValid else { return .none }
                let id = link.pointer.circle
                // Scanning again is asking again: a decline is forgotten.
                let undeclined = state.declined.remove(id) != nil
                state.scanned[id] = Invitation(pointer: link.pointer, from: link.via.identity)
                state.invitations = state.invitationList()
                return undeclined ? saveMarks(state) : .none

            case let .invite(id, people):
                return invite(&state, id, people)

            case let .ban(id, person):
                return ban(&state, id, person, lifted: false)

            case let .restore(id, person):
                return ban(&state, id, person, lifted: true)

            case let .setModerator(id, person, isModerator):
                return change(&state, id) { [book = state.book] circle in
                    guard circle.kind == .open else { return .refused(Self.unknownGroupMessage) }
                    if isModerator {
                        guard book.isParticipant(person, in: id) else { return .refused(Self.notMemberMessage) }
                        guard !circle.members.contains(person) else { return .unchanged }
                        guard circle.members.count < CircleBook.maxMembers else {
                            return .refused(Self.tooManyModeratorsMessage)
                        }
                        return .roster(name: circle.name, members: circle.members.union([person]))
                    }
                    guard person != circle.owner else { return .refused(Self.cannotRemoveOwnerMessage) }
                    guard circle.members.contains(person) else { return .unchanged }
                    return .roster(name: circle.name, members: circle.members.subtracting([person]))
                }

            case let .rename(id, to: name):
                return change(&state, id) { circle in
                    guard let valid = Self.validName(name) else { return .refused(Self.invalidNameMessage) }
                    guard valid != circle.name else { return .unchanged }
                    return .roster(name: valid, members: circle.members)
                }

            case let .add(id, people):
                return change(&state, id) { [friends = state.friends] circle in
                    guard circle.kind == .group else { return .refused(Self.unknownGroupMessage) }
                    let new = people.subtracting(circle.members)
                    guard !new.isEmpty else { return .unchanged }
                    guard new.isSubset(of: friends) else { return .refused(Self.notFriendMessage) }
                    let members = circle.members.union(new)
                    guard members.count <= CircleBook.maxMembers else { return .refused(Self.tooManyMessage) }
                    return .roster(name: circle.name, members: members)
                }

            case let .remove(id, person):
                return change(&state, id) { circle in
                    guard circle.kind == .group else { return .refused(Self.unknownGroupMessage) }
                    guard person != circle.owner else { return .refused(Self.ownerCannotLeaveMessage) }
                    guard circle.members.contains(person) else { return .refused(Self.notMemberMessage) }
                    return .roster(name: circle.name, members: circle.members.subtracting([person]))
                }

            case let .delete(id):
                let isOpen = state.book.circles[id]?.kind == .open
                let deleted = change(&state, id) { circle in
                    .roster(name: circle.name, members: [])
                }
                // A deleted public group leaves my profile too.
                guard isOpen, state.book.circles[id]?.dissolved == true else { return deleted }
                return .concatenate(deleted, retractMyCards(&state, id))

            case let .leave(id):
                return leave(&state, id)

            case let .acceptTapped(id):
                guard state.pending[id: id] != nil else { return .none }
                let before = state.groups
                state.refusal = nil
                state.accepted.insert(id)
                return .concatenate(saveAccepted(state.accepted), refresh(&state, before: before))

            case let .declineTapped(id):
                guard state.pending[id: id] != nil else { return .none }
                return leave(&state, id)

            case let .recordsStored(records):
                return recordsStored(&state, records)

            case let .friendsChanged(friends):
                state.friends = friends
                state.newGroup?.friends = friends
                return state.detail == nil ? .none : .send(.detail(.presented(.friendsChanged(friends))))

            case let .peopleChanged(people):
                state.people = people
                state.newGroup?.people = people
                return state.detail == nil ? .none : .send(.detail(.presented(.peopleChanged(people))))

            case let .blockedChanged(blocked):
                guard blocked != state.blocked else { return .none }
                state.blocked = blocked
                state.detail?.blocked = blocked
                state.detail?.members?.blocked = blocked
                state.detail?.refold()
                let before = state.groups
                return refresh(&state, before: before)

            case let .hiddenWordsChanged(words):
                guard words != state.hiddenWords else { return .none }
                state.hiddenWords = words
                state.detail?.hiddenWords = words
                state.detail?.refold()
                let before = state.groups
                return refresh(&state, before: before)

            case .newGroupTapped:
                state.refusal = nil
                state.newGroup = NewGroupFeature.State(friends: state.friends, people: state.people)
                return .none

            case let .groupTapped(id):
                guard let circle = state.groups[id: id] else { return .none }
                state.refusal = nil
                state.detail = GroupDetailFeature.State(
                    me: state.me, circle: circle,
                    records: state.records.values.filter { $0.envelope.scope == .circle(id) },
                    people: state.people, friends: state.friends, blocked: state.blocked,
                    participants: state.book.participants(of: id), banned: state.book.open[id]?.banned ?? [],
                    hiddenWords: state.hiddenWords)
                let myContact = state.myContact
                state.detail?.myContact = myContact
                return .none

            case .refusalDismissed:
                state.refusal = nil
                return .none

            case let .newGroup(.presented(.delegate(.create(name, members, isPublic)))):
                return create(&state, name: name, members: members, isPublic: isPublic)

            case let .detail(.presented(.delegate(.publish(envelope)))):
                mergeGroupRecords(&state, [ReceivedRecord(envelope, receivedAt: nowMillis)])
                return .send(.delegate(.publish(envelope)))

            case let .detail(.presented(.delegate(.openProfile(person)))):
                return .send(.delegate(.openProfile(person)))

            case let .detail(.presented(.members(.presented(.delegate(request))))):
                guard let id = state.detail?.circle.id else { return .none }
                switch request {
                case .openProfile:
                    return .none   // the group page forwards it
                case let .remove(person):
                    return .send(.remove(id, person))
                case let .add(people):
                    return .send(.add(id, people))
                case let .rename(name):
                    return .send(.rename(id, to: name))
                case .delete:
                    return .send(.delete(id))
                case .leave:
                    return .send(.leave(id))
                case let .invite(people):
                    return .send(.invite(id, people))
                case let .ban(person):
                    return .send(.ban(id, person))
                case let .restore(person):
                    return .send(.restore(id, person))
                case let .setModerator(person, isModerator):
                    return .send(.setModerator(id, person, isModerator))
                }

            case .newGroup, .detail:
                return .none

            case .delegate:
                return .none
            }
        }
        .ifLet(\.$newGroup, action: \.newGroup) {
            NewGroupFeature()
        }
        .ifLet(\.$detail, action: \.detail) {
            GroupDetailFeature()
        }
    }

    // MARK: - Changes

    private enum Change {
        case roster(name: String, members: Set<IdentityHash>)
        case refused(String)
        case unchanged
    }

    private func refuse(_ state: inout State, _ message: String) -> Effect<Action> {
        state.refusal = message
        state.newGroup?.error = message
        return state.detail == nil ? .none : .send(.detail(.presented(.refused(message))))
    }

    /// An owner-only roster change to group `id`: `decide` returns the next roster or a refusal.
    private func change(_ state: inout State, _ id: CircleID, _ decide: (Circle) -> Change) -> Effect<Action> {
        guard let circle = state.book.circles[id], !circle.dissolved else {
            return refuse(&state, Self.unknownGroupMessage)
        }
        let isMine: Bool
        switch circle.kind {
        case .group: isMine = circle.members.contains(state.me) && !state.left.contains(id)
        case .open: isMine = state.book.isParticipant(state.me, in: id)
        case .friends, .personal: isMine = false
        }
        guard isMine else { return refuse(&state, Self.unknownGroupMessage) }
        guard circle.owner == state.me else { return refuse(&state, Self.notOwnerMessage) }
        switch decide(circle) {
        case let .refused(message):
            return refuse(&state, message)
        case .unchanged:
            state.refusal = nil
            return .none
        case let .roster(name, members):
            state.refusal = nil
            return publishRoster(&state, circle: circle, name: name, members: members)
        }
    }

    private func create(_ state: inout State, name: String, members: Set<IdentityHash>,
                        isPublic: Bool) -> Effect<Action> {
        guard let valid = Self.validName(name) else { return refuse(&state, Self.invalidNameMessage) }
        if isPublic { return createPublic(&state, name: valid) }
        let others = members.subtracting([state.me])
        guard !others.isEmpty else { return refuse(&state, Self.noMembersMessage) }
        guard others.isSubset(of: state.friends) else { return refuse(&state, Self.notFriendMessage) }
        guard others.count + 1 <= CircleBook.maxMembers else { return refuse(&state, Self.tooManyMessage) }
        let nonce = CircleNonce(unchecked: withUnsafeBytes(of: uuid().uuid) { Data($0) })
        let id = CircleID.derived(owner: state.me, nonce: nonce)
        let circle = Circle(id: id, kind: .group, owner: state.me, name: valid, members: [state.me], revision: 0,
                            nonce: nonce)
        state.refusal = nil
        let effect = publishRoster(&state, circle: circle, name: valid, members: others.union([state.me]))
        if state.refusal == nil { state.newGroup = nil }
        return effect
    }

    /// Signs the next roster of `circle` (revision + 1), folds it in, publishes it, and refreshes.
    private func publishRoster(_ state: inout State, circle: Circle, name: String,
                               members: Set<IdentityHash>) -> Effect<Action> {
        let before = state.groups
        let bansBefore = state.bans
        let publish = signAndFold(&state, circle: circle, name: name, members: members)
        // A public group's new moderator list can revive or void bans: the feed must hear of it.
        let bans = state.bans
        let bansChanged: Effect<Action> = bans == bansBefore ? .none : .send(.delegate(.bansChanged(bans)))
        return .concatenate(publish, bansChanged, refresh(&state, before: before))
    }

    /// Signs the next roster of `circle` (revision + 1) and folds it in; the effect publishes it.
    private func signAndFold(_ state: inout State, circle: Circle, name: String,
                             members: Set<IdentityHash>) -> Effect<Action> {
        let body = RosterBody(circle: circle.id, kind: circle.kind, name: name, members: members.sorted(),
                              revision: circle.revision + 1, nonce: circle.nonce)
        guard let record = try? signer.sign(body, kind: .roster, scope: .circle(circle.id), issuedAt: nowMillis),
              let envelope = RecordEnvelope(record)
        else { return refuse(&state, Self.signingFailedMessage) }
        _ = state.apply(record)
        return .send(.delegate(.publish(envelope)))
    }

    /// Leave (a group I am in) or Decline (a pending one): a `leave` record, hidden at once.
    private func leave(_ state: inout State, _ id: CircleID) -> Effect<Action> {
        guard let circle = state.groups[id: id] ?? state.pending[id: id] else {
            return refuse(&state, Self.unknownGroupMessage)
        }
        guard circle.owner != state.me else { return refuse(&state, Self.ownerCannotLeaveMessage) }
        guard let record = try? signer.sign(LeaveBody(circle: id), kind: .leave, scope: .circle(id), issuedAt: nowMillis),
              let envelope = RecordEnvelope(record)
        else { return refuse(&state, Self.signingFailedMessage) }
        state.refusal = nil
        let before = state.groups
        if circle.kind == .open {
            // Membership is self-signed: my `leave` takes me out here at once, and my card goes.
            state.book.applyMembership(envelope)
            return .concatenate(.send(.delegate(.publish(envelope))), retractMyCards(&state, id),
                                refresh(&state, before: before))
        }
        state.left.insert(id)
        var save = Effect<Action>.none
        if state.accepted.remove(id) != nil { save = saveAccepted(state.accepted) }
        return .concatenate(.send(.delegate(.publish(envelope))), save, refresh(&state, before: before))
    }

    private func saveAccepted(_ accepted: Set<CircleID>) -> Effect<Action> {
        .run { [groupAcceptances] _ in groupAcceptances.save(accepted) }
    }

    // MARK: - Public groups

    /// A public group: a charter of kind `open` listing only me, then my card for it.
    private func createPublic(_ state: inout State, name: String) -> Effect<Action> {
        let nonce = CircleNonce(unchecked: withUnsafeBytes(of: uuid().uuid) { Data($0) })
        let id = CircleID.derived(owner: state.me, nonce: nonce)
        let circle = Circle(id: id, kind: .open, owner: state.me, name: name, members: [state.me], revision: 0,
                            nonce: nonce)
        state.refusal = nil
        let before = state.groups
        let roster = signAndFold(&state, circle: circle, name: name, members: [state.me])
        guard state.refusal == nil, let charter = state.book.circles[id] else { return roster }
        state.newGroup = nil
        return .concatenate(roster, publishCard(&state, charter), refresh(&state, before: before))
    }

    /// Starts joining a public group: remembered (across launches), the sync layer told, and the
    /// group fetched from `via`. When the charter is already here the join goes at once.
    private func join(_ state: inout State, _ pointer: GroupPointer, via: IdentityHash) -> Effect<Action> {
        let id = pointer.circle
        guard pointer.isValid,
              !state.book.isParticipant(state.me, in: id),
              !state.book.isBanned(state.me, in: id),
              state.joining[id] == nil
        else { return .none }
        if let known = state.book.circles[id], known.kind != .open || known.dissolved { return .none }
        let before = state.groups
        state.refusal = nil
        state.joining[id] = Joining(pointer: pointer, via: via)
        return .concatenate(
            saveMarks(state),
            .send(.delegate(.joinStarted(id))),
            .send(.delegate(.pull(.circle(id), from: via))),
            resolveJoining(&state),
            refresh(&state, before: before))
    }

    /// For every join in progress whose charter has arrived: a public group I may join gets my
    /// `join` and my card; anything else (dissolved, not public, banned, already in) just ends the
    /// wait. A join whose charter is still missing keeps waiting.
    private func resolveJoining(_ state: inout State) -> Effect<Action> {
        var effects: [Effect<Action>] = []
        let ready = state.joiningList.filter { state.book.circles[$0.pointer.circle] != nil }
        guard !ready.isEmpty else { return .none }
        for entry in ready {
            let id = entry.pointer.circle
            state.joining[id] = nil
            guard let circle = state.book.circles[id], circle.kind == .open, !circle.dissolved,
                  !state.book.isBanned(state.me, in: id), !state.book.isParticipant(state.me, in: id),
                  let envelope = sign(JoinBody(circle: id), kind: .join, scope: .circle(id))
            else { continue }
            state.book.applyMembership(envelope)
            effects.append(.send(.delegate(.publish(envelope))))
            effects.append(publishCard(&state, circle))
        }
        return .concatenate([saveMarks(state)] + effects)
    }

    /// My `groupCard` for public group `circle` in my public log, folded in and published.
    private func publishCard(_ state: inout State, _ circle: Circle) -> Effect<Action> {
        guard let nonce = circle.nonce,
              let envelope = sign(GroupPointer(circle: circle.id, owner: circle.owner, nonce: nonce, name: circle.name),
                                  kind: .groupCard, scope: .publicLog(state.me))
        else { return .none }
        state.cards.add([envelope])
        return .send(.delegate(.publish(envelope)))
    }

    /// Retracts every card of mine for group `id` (leaving, deleting, being banned).
    private func retractMyCards(_ state: inout State, _ id: CircleID) -> Effect<Action> {
        var effects: [Effect<Action>] = []
        for card in state.cards.cardIDs(of: state.me, circle: id) {
            guard let envelope = sign(RetractBody(target: card), kind: .retract, scope: .publicLog(state.me))
            else { continue }
            state.cards.add([envelope])
            effects.append(.send(.delegate(.publish(envelope))))
        }
        return .concatenate(effects)
    }

    /// Any participant of a public group invites friends who are not in it and not blocked: one
    /// `invite` record each, in our direct scope. Anyone else picked is skipped.
    private func invite(_ state: inout State, _ id: CircleID, _ people: Set<IdentityHash>) -> Effect<Action> {
        guard let circle = state.book.circles[id], circle.kind == .open, !circle.dissolved,
              state.book.isParticipant(state.me, in: id), let nonce = circle.nonce
        else { return refuse(&state, Self.unknownGroupMessage) }
        let pointer = GroupPointer(circle: id, owner: circle.owner, nonce: nonce, name: circle.name)
        let chosen = people.intersection(state.friends).subtracting(state.blocked).subtracting([state.me])
            .filter { !state.book.isParticipant($0, in: id) }
        state.refusal = nil
        var effects: [Effect<Action>] = []
        for person in chosen.sorted() {
            guard let envelope = sign(pointer, kind: .invite, scope: .direct(state.me, person)) else { continue }
            effects.append(.send(.delegate(.publish(envelope))))
        }
        return .concatenate(effects)
    }

    /// A moderator removes (`lifted` false) or restores someone in a public group: a `ban` record,
    /// folded in at once. Nobody removes the owner; only the owner removes a moderator, and that
    /// also takes them off the charter (a new revision) in the same step.
    private func ban(_ state: inout State, _ id: CircleID, _ person: IdentityHash, lifted: Bool) -> Effect<Action> {
        guard let circle = state.book.circles[id], circle.kind == .open, !circle.dissolved,
              state.book.isParticipant(state.me, in: id)
        else { return refuse(&state, Self.unknownGroupMessage) }
        guard circle.members.contains(state.me) else { return refuse(&state, Self.notModeratorMessage) }
        guard person != circle.owner else { return refuse(&state, Self.cannotRemoveOwnerMessage) }
        guard person != state.me else { return .none }
        let isBanned = state.book.isBanned(person, in: id)
        if lifted {
            guard isBanned else { return .none }
        } else {
            guard !isBanned else { return .none }
            if circle.members.contains(person), circle.owner != state.me {
                return refuse(&state, Self.notOwnerMessage)
            }
        }
        guard let envelope = sign(BanBody(circle: id, member: person, lifted: lifted), kind: .ban, scope: .circle(id))
        else { return refuse(&state, Self.signingFailedMessage) }
        state.refusal = nil
        let before = state.groups
        let bansBefore = state.bans
        state.book.applyMembership(envelope)
        var effects: [Effect<Action>] = [.send(.delegate(.publish(envelope)))]
        if !lifted, circle.members.contains(person), let current = state.book.circles[id] {
            effects.append(signAndFold(&state, circle: current, name: current.name,
                                       members: current.members.subtracting([person])))
        }
        let bans = state.bans
        if bans != bansBefore { effects.append(.send(.delegate(.bansChanged(bans)))) }
        effects.append(refresh(&state, before: before))
        return .concatenate(effects)
    }

    private func sign<Body: Codable & Equatable & Sendable>(_ body: Body, kind: RecordKind,
                                                            scope: SocialKernel.Scope) -> RecordEnvelope? {
        guard let record = try? signer.sign(body, kind: kind, scope: scope, issuedAt: nowMillis) else { return nil }
        return RecordEnvelope(record)
    }

    private func saveMarks(_ state: State) -> Effect<Action> {
        let marks = GroupMarks(joining: Array(state.joining.values), declined: state.declined)
        return .run { [groupAcceptances] _ in groupAcceptances.saveMarks(marks) }
    }

    /// Recomputes `groups` and `pending`; closes a group page whose group is gone and updates an
    /// open one; hands the list up if it changed.
    private func refresh(_ state: inout State, before: IdentifiedArrayOf<Circle>) -> Effect<Action> {
        state.groups = state.visibleGroups()
        state.pending = state.pendingGroups()
        let invitations = state.invitationList()
        if invitations != state.invitations { state.invitations = invitations }
        var effects: [Effect<Action>] = []
        if let open = state.detail?.circle.id {
            if let circle = state.groups[id: open] {
                if circle != state.detail?.circle {
                    effects.append(.send(.detail(.presented(.circleChanged(circle)))))
                }
                if circle.kind == .open {
                    let participants = state.book.participants(of: open)
                    let banned = state.book.open[open]?.banned ?? []
                    if participants != state.detail?.participants || banned != state.detail?.banned {
                        effects.append(.send(.detail(.presented(.membershipChanged(participants: participants,
                                                                                   banned: banned)))))
                    }
                }
            } else {
                state.detail = nil
            }
        }
        if state.groups != before {
            effects.append(.send(.delegate(.groupsChanged(Array(state.groups)))))
        }
        return .concatenate(effects)
    }

    // MARK: - Incoming

    private func recordsStored(_ state: inout State, _ records: [ReceivedRecord]) -> Effect<Action> {
        let before = state.groups
        let bansBefore = state.bans
        state.cards.add(records.map(\.envelope))
        for record in records.map(\.envelope) where record.kind == .invite && record.author != state.me {
            guard case .direct = record.scope, let parties = record.scope.parties,
                  parties.low == state.me || parties.high == state.me
            else { continue }
            state.inviteRecords[record.id] = record
        }

        // Rosters and leaves in the order they were written, so a leave and the roster that answers
        // it settle the same way on every device.
        let ordered = records.map(\.envelope)
            .filter { $0.kind == .roster || $0.kind == .leave }
            .sorted { ($0.issuedAt, $0.id) < ($1.issuedAt, $1.id) }
        let membership = records.map(\.envelope)
            .filter { [.join, .leave, .ban].contains($0.kind) }
            .sorted { ($0.issuedAt, $0.id) < ($1.issuedAt, $1.id) }
        // Leaves this owner must answer: leaver to the leave's `issuedAt`, per group.
        var leavers: [CircleID: [IdentityHash: UInt64]] = [:]
        let acceptedBefore = state.accepted
        for envelope in ordered {
            guard case let .circle(id) = envelope.scope else { continue }
            switch envelope.kind {
            case .roster:
                guard let roster = envelope.decode(RosterBody.self) else { continue }
                if roster.body.kind == .open {
                    _ = state.apply(roster)
                    continue
                }
                guard roster.body.kind == .group else { continue }
                let wasMember = state.book.circles[id]?.members.contains(state.me) ?? false
                guard state.apply(roster) else { continue }
                // Listed again after a roster that had dropped me: re-added, so no longer left.
                if !wasMember, state.book.circles[id]?.members.contains(state.me) == true {
                    state.left.remove(id)
                }
            case .leave:
                guard let leave = envelope.decode(LeaveBody.self), leave.body.circle == id,
                      let circle = state.book.circles[id], circle.kind == .group, !circle.dissolved,
                      circle.members.contains(envelope.author),
                      state.leaveCounts(envelope, in: id)
                else { continue }
                if envelope.author == state.me {
                    state.left.insert(id)
                    state.accepted.remove(id)
                } else if circle.owner == state.me {
                    leavers[id, default: [:]][envelope.author] = envelope.issuedAt
                }
            default:
                continue
            }
        }
        // Public groups: self-signed joins and leaves and moderators' bans, after the charters.
        for envelope in membership {
            state.book.applyMembership(envelope)
        }

        mergeGroupRecords(&state, records)
        var effects: [Effect<Action>] = []
        if state.accepted != acceptedBefore { effects.append(saveAccepted(state.accepted)) }
        effects.append(resolveJoining(&state))
        let bans = state.bans
        if bans != bansBefore {
            effects.append(.send(.delegate(.bansChanged(bans))))
            // Banned: the group leaves my profile too.
            for id in bans.keys.sorted() where bans[id]?.contains(state.me) == true {
                effects.append(retractMyCards(&state, id))
            }
        }
        // The open page's records are handed down at the end, once `refresh` has said whether the
        // page is still open (being banned closes it).
        // As owner, answer each group's leaves with one roster without the leavers (revision + 1).
        // A leaver re-added by a roster issued after their leave (later in this same batch, as a
        // launch replays everything) stays.
        for id in leavers.keys.sorted() {
            guard let circle = state.book.circles[id], !circle.dissolved, circle.owner == state.me else { continue }
            let since = state.memberSince[id] ?? [:]
            let gone = Set((leavers[id] ?? [:]).filter { $0.value > (since[$0.key] ?? 0) }.keys)
            let remaining = circle.members.subtracting(gone)
            guard remaining != circle.members else { continue }
            effects.append(signAndFold(&state, circle: circle, name: circle.name, members: remaining))
        }
        effects.append(refresh(&state, before: before))
        if let open = state.detail?.circle.id {
            let forOpen = records.filter { $0.envelope.scope == .circle(open) }
            if !forOpen.isEmpty { effects.append(.send(.detail(.presented(.recordsStored(forOpen))))) }
        }
        return .concatenate(effects)
    }

    /// Keeps post-side records of group circles I know (rosters are folded first, and the sync layer
    /// holds a circle's records until its roster arrives).
    private func mergeGroupRecords(_ state: inout State, _ incoming: [ReceivedRecord]) {
        for record in incoming where FeedFeature.State.foldedKinds.contains(record.envelope.kind) {
            guard case let .circle(id) = record.envelope.scope,
                  let kind = state.book.circles[id]?.kind, kind == .group || kind == .open
            else { continue }
            if let seen = state.records[record.envelope.id], seen.receivedAt <= record.receivedAt { continue }
            state.records[record.envelope.id] = record
        }
    }

    private var nowMillis: UInt64 { UInt64(max(0, now.timeIntervalSince1970 * 1000)) }
}

/// "New group": a name, then friends picked with checkmarks. Create hands the choice up; the parent
/// (`GroupsFeature`) checks it, publishes the first roster, and closes this, or shows why not.
@Reducer
public struct NewGroupFeature {
    @ObservableState
    public struct State: Equatable {
        public var name: String
        public var selected: Set<IdentityHash>
        public var friends: Set<IdentityHash>
        public var people: People
        public var error: String?
        /// The "Public group" switch: off by default. On, the friend picker is hidden.
        public var isPublic: Bool

        public init(name: String = "", selected: Set<IdentityHash> = [], friends: Set<IdentityHash> = [],
                    people: People = People(), isPublic: Bool = false) {
            self.name = name
            self.selected = selected
            self.friends = friends
            self.people = people
            self.isPublic = isPublic
            error = nil
        }

        public static let publicTitle = "Public group"
        public static let publicFootnote = "Anyone can join, read and post. This cannot be changed later."

        /// My friends by name (ties by id).
        public var friendsByName: [IdentityHash] {
            friends.sorted { a, b in
                let na = people.name(of: a), nb = people.name(of: b)
                return na != nb ? na.localizedCaseInsensitiveCompare(nb) == .orderedAscending : a < b
            }
        }

        /// Me included.
        public var memberCount: Int { selected.count + 1 }
        public var countText: String { "\(memberCount) of \(CircleBook.maxMembers) members, you included" }
        public var canCreate: Bool {
            guard GroupsFeature.validName(name) != nil else { return false }
            return isPublic || (!selected.isEmpty && memberCount <= CircleBook.maxMembers)
        }
    }

    public enum Action: BindableAction {
        case binding(BindingAction<State>)
        case friendToggled(IdentityHash)
        case createTapped
        case cancelTapped
        case delegate(Delegate)

        @CasePathable
        public enum Delegate: Equatable {
            case create(name: String, members: Set<IdentityHash>, isPublic: Bool)
        }
    }

    @Dependency(\.dismiss) var dismiss

    public init() {}

    public var body: some ReducerOf<Self> {
        BindingReducer()
        Reduce { state, action in
            switch action {
            case .binding:
                state.error = nil
                return .none
            case let .friendToggled(person):
                guard state.friends.contains(person) else { return .none }
                if state.selected.contains(person) {
                    state.selected.remove(person)
                } else {
                    state.selected.insert(person)
                }
                state.error = nil
                return .none
            case .createTapped:
                return .send(.delegate(.create(name: state.name, members: state.isPublic ? [] : state.selected,
                                               isPublic: state.isPublic)))
            case .cancelTapped:
                return .run { [dismiss] _ in await dismiss() }
            case .delegate:
                return .none
            }
        }
    }
}

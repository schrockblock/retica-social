import Foundation
import ComposableArchitecture
import SocialKernel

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

        private func mine(_ circle: Circle) -> Bool {
            circle.kind == .group && !circle.dissolved && circle.members.contains(me) && !left.contains(circle.id)
        }

        private func isPending(_ circle: Circle) -> Bool {
            circle.owner != me && !accepted.contains(circle.id)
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
            Self.byName(book.circles.values.filter { mine($0) && isPending($0) && !blocked.contains($0.owner) })
        }

        /// "You were added by <owner>" for a group I did not create; nil for my own.
        public func addedByLine(for group: Circle) -> String? {
            group.owner == me ? nil : "You were added by \(people.name(of: group.owner))"
        }

        /// "<Owner> added you to <Group>", for a pending group.
        public func pendingLine(for group: Circle) -> String {
            "\(people.name(of: group.owner)) added you to \(group.name)"
        }

        /// Applies `roster`; when it applies, notes when each newly listed member joined and forgets
        /// my acceptance if it drops me. Returns whether it applied.
        mutating func apply(_ roster: SignedRecord<RosterBody>) -> Bool {
            let id = roster.body.circle
            let before = book.circles[id]?.members ?? []
            guard book.apply(roster) else { return false }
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

    public enum Action {
        /// Create a group named `name` with these friends (I am added as its owner).
        case create(name: String, members: Set<IdentityHash>)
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
        }
    }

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
            case let .create(name, members):
                return create(&state, name: name, members: members)

            case let .rename(id, to: name):
                return change(&state, id) { circle in
                    guard let valid = Self.validName(name) else { return .refused(Self.invalidNameMessage) }
                    guard valid != circle.name else { return .unchanged }
                    return .roster(name: valid, members: circle.members)
                }

            case let .add(id, people):
                return change(&state, id) { [friends = state.friends] circle in
                    let new = people.subtracting(circle.members)
                    guard !new.isEmpty else { return .unchanged }
                    guard new.isSubset(of: friends) else { return .refused(Self.notFriendMessage) }
                    let members = circle.members.union(new)
                    guard members.count <= CircleBook.maxMembers else { return .refused(Self.tooManyMessage) }
                    return .roster(name: circle.name, members: members)
                }

            case let .remove(id, person):
                return change(&state, id) { circle in
                    guard person != circle.owner else { return .refused(Self.ownerCannotLeaveMessage) }
                    guard circle.members.contains(person) else { return .refused(Self.notMemberMessage) }
                    return .roster(name: circle.name, members: circle.members.subtracting([person]))
                }

            case let .delete(id):
                return change(&state, id) { circle in
                    .roster(name: circle.name, members: [])
                }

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
                    people: state.people, friends: state.friends, blocked: state.blocked)
                return .none

            case .refusalDismissed:
                state.refusal = nil
                return .none

            case let .newGroup(.presented(.delegate(.create(name, members)))):
                return create(&state, name: name, members: members)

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
        guard let circle = state.book.circles[id], circle.kind == .group, !circle.dissolved,
              circle.members.contains(state.me), !state.left.contains(id)
        else { return refuse(&state, Self.unknownGroupMessage) }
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

    private func create(_ state: inout State, name: String, members: Set<IdentityHash>) -> Effect<Action> {
        guard let valid = Self.validName(name) else { return refuse(&state, Self.invalidNameMessage) }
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
        let publish = signAndFold(&state, circle: circle, name: name, members: members)
        return publish.concatenate(with: refresh(&state, before: before))
    }

    /// Signs the next roster of `circle` (revision + 1) and folds it in; the effect publishes it.
    private func signAndFold(_ state: inout State, circle: Circle, name: String,
                             members: Set<IdentityHash>) -> Effect<Action> {
        let body = RosterBody(circle: circle.id, kind: .group, name: name, members: members.sorted(),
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
        state.left.insert(id)
        var save = Effect<Action>.none
        if state.accepted.remove(id) != nil { save = saveAccepted(state.accepted) }
        return .concatenate(.send(.delegate(.publish(envelope))), save, refresh(&state, before: before))
    }

    private func saveAccepted(_ accepted: Set<CircleID>) -> Effect<Action> {
        .run { [groupAcceptances] _ in groupAcceptances.save(accepted) }
    }

    /// Recomputes `groups` and `pending`; closes a group page whose group is gone and updates an
    /// open one; hands the list up if it changed.
    private func refresh(_ state: inout State, before: IdentifiedArrayOf<Circle>) -> Effect<Action> {
        state.groups = state.visibleGroups()
        state.pending = state.pendingGroups()
        var effects: [Effect<Action>] = []
        if let open = state.detail?.circle.id {
            if let circle = state.groups[id: open] {
                if circle != state.detail?.circle {
                    effects.append(.send(.detail(.presented(.circleChanged(circle)))))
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

        // Rosters and leaves in the order they were written, so a leave and the roster that answers
        // it settle the same way on every device.
        let ordered = records.map(\.envelope)
            .filter { $0.kind == .roster || $0.kind == .leave }
            .sorted { ($0.issuedAt, $0.id) < ($1.issuedAt, $1.id) }
        // Leaves this owner must answer: leaver to the leave's `issuedAt`, per group.
        var leavers: [CircleID: [IdentityHash: UInt64]] = [:]
        let acceptedBefore = state.accepted
        for envelope in ordered {
            guard case let .circle(id) = envelope.scope else { continue }
            switch envelope.kind {
            case .roster:
                guard let roster = envelope.decode(RosterBody.self), roster.body.kind == .group else { continue }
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

        mergeGroupRecords(&state, records)
        var effects: [Effect<Action>] = []
        if state.accepted != acceptedBefore { effects.append(saveAccepted(state.accepted)) }
        if let open = state.detail?.circle.id {
            let forOpen = records.filter { $0.envelope.scope == .circle(open) }
            if !forOpen.isEmpty { effects.append(.send(.detail(.presented(.recordsStored(forOpen))))) }
        }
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
        return .concatenate(effects)
    }

    /// Keeps post-side records of group circles I know (rosters are folded first, and the sync layer
    /// holds a circle's records until its roster arrives).
    private func mergeGroupRecords(_ state: inout State, _ incoming: [ReceivedRecord]) {
        for record in incoming where FeedFeature.State.foldedKinds.contains(record.envelope.kind) {
            guard case let .circle(id) = record.envelope.scope, state.book.circles[id]?.kind == .group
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

        public init(name: String = "", selected: Set<IdentityHash> = [], friends: Set<IdentityHash> = [],
                    people: People = People()) {
            self.name = name
            self.selected = selected
            self.friends = friends
            self.people = people
            error = nil
        }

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
            GroupsFeature.validName(name) != nil && !selected.isEmpty && memberCount <= CircleBook.maxMembers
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
            case create(name: String, members: Set<IdentityHash>)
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
                return .send(.delegate(.create(name: state.name, members: state.selected)))
            case .cancelTapped:
                return .run { [dismiss] _ in await dismiss() }
            case .delegate:
                return .none
            }
        }
    }
}

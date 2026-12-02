import Foundation
import ComposableArchitecture
import SocialKernel

/// One group's page: a header, a composer fixed to the group, the group's posts newest first, and
/// the member list.
///
/// The posts are a pure fold (`FeedFold.items`) over the post, comment, reaction and retract records
/// in the group's scope that the parent hands down. Whatever I publish here (a post, a comment, a
/// reaction, a retract) is merged into the fold at once and handed up as `delegate(.publish)`.
/// Membership changes made in the member list are handled by `GroupsFeature`, which watches the
/// member list's delegate actions.
@Reducer
public struct GroupDetailFeature {
    @ObservableState
    public struct State: Equatable {
        public var me: IdentityHash
        public var circle: Circle
        public var items: IdentifiedArrayOf<FeedItem>
        /// The raw material of the fold: this group's post, comment, reaction and retract records.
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

        public init(me: IdentityHash, circle: Circle, records: [ReceivedRecord] = [], people: People = People(),
                    friends: Set<IdentityHash> = [], blocked: Set<IdentityHash> = []) {
            self.me = me
            self.circle = circle
            self.people = people
            self.friends = friends
            self.blocked = blocked
            self.records = [:]
            items = []
            composer = ComposerFeature.State(me: me, groups: [circle], fixedAudience: .circle(circle.id))
            post = nil
            members = nil
            merge(records)
            refold()
        }

        public var scope: SocialKernel.Scope { .circle(circle.id) }
        public var memberCountText: String { GroupsFeature.memberCountText(circle.members.count) }
        public var prompt: String { "Write something to \(circle.name)…" }
        public var circleNames: [CircleID: String] { [circle.id: circle.name] }

        mutating func merge(_ incoming: [ReceivedRecord]) {
            for record in incoming
            where record.envelope.scope == scope && FeedFeature.State.foldedKinds.contains(record.envelope.kind) {
                if let seen = records[record.envelope.id], seen.receivedAt <= record.receivedAt { continue }
                records[record.envelope.id] = record
            }
        }

        mutating func refold() {
            let scope = self.scope
            let blocked = self.blocked
            let folded = FeedFold.items(
                me: me,
                records: records.values
                    .filter { !blocked.contains($0.envelope.author) }
                    .map { ($0.envelope, receivedAt: $0.receivedAt) },
                canRead: { $0 == scope })
            items = IdentifiedArray(uniqueElements: folded)
            guard let open = post else { return }
            if let item = items[id: open.item.id] {
                var updated = open
                updated.item = item
                updated.people = people
                updated.circleNames = circleNames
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
        case peopleChanged(People)
        case friendsChanged(Set<IdentityHash>)
        /// A refusal from `GroupsFeature` for something asked in the member list.
        case refused(String?)
        case postTapped(RecordID)
        case authorTapped(IdentityHash)
        case membersTapped
        case delegate(Delegate)

        @CasePathable
        public enum Delegate: Equatable {
            /// A record I signed here (post, comment, reaction or retract), to store and send.
            case publish(RecordEnvelope)
            case openProfile(IdentityHash)
        }
    }

    @Dependency(\.date.now) var now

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
                return .send(.composer(.groupsChanged([circle])))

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
                guard let item = state.items[id: id] else { return .none }
                state.post = PostDetailFeature.State(
                    me: state.me, item: item, people: state.people, circleNames: state.circleNames)
                return .none

            case let .authorTapped(person):
                return .send(.delegate(.openProfile(person)))

            case .membersTapped:
                state.members = GroupMembersFeature.State(
                    me: state.me, circle: state.circle, people: state.people, friends: state.friends)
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

        public init(me: IdentityHash, circle: Circle, people: People = People(), friends: Set<IdentityHash> = [],
                    refusal: String? = nil) {
            self.me = me
            self.circle = circle
            self.people = people
            self.friends = friends
            self.refusal = refusal
        }

        public var isOwner: Bool { circle.owner == me }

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
        case delegate(Delegate)

        @CasePathable
        public enum Delegate: Equatable {
            case openProfile(IdentityHash)
            case remove(IdentityHash)
            case add(Set<IdentityHash>)
            case rename(String)
            case delete
            case leave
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
            case .delegate:
                return .none
            }
        }
    }
}

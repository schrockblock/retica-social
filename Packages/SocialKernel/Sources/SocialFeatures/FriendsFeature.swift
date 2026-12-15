import Foundation
import ComposableArchitecture
import SocialKernel

/// The Friends tab: incoming and sent requests, my friends, "My code" and "Scan", and the profiles
/// opened from it.
///
/// Friendship state is a fold (`FriendBook.rebuild`) over the `friendRequest`, `friendAccept` and
/// `unfriend` records I hold. Records I write are folded in at once (so a second tap is refused and
/// the screen updates immediately) and handed to the parent with `delegate(.publish)`, which
/// forwards them to the sync layer. The parent feeds every stored record back through
/// `recordsStored`; ones already held are ignored.
///
/// Whenever the fold's set of friends changes, I sign and publish a new roster of my Friends circle
/// (friends plus me, revision one higher than the newest I hold) unless the newest roster I hold
/// already lists exactly those members, and tell the parent the new friend set.
@Reducer
public struct FriendsFeature {
    @ObservableState
    public struct State: Equatable {
        public var me: IdentityHash
        /// My ID code, for "My code". nil if the public key given was not a valid identity key.
        public var myContact: ContactID?
        public var book: FriendBook
        public var people: People
        /// Every circle roster I hold. My own Friends roster gives the current revision; a
        /// friend's gives their friends list.
        public var circles: CircleBook
        /// The friendship records the book is folded from.
        public var friendshipRecords: RecordSet
        /// People whose request I ignored. Local and in memory only: the request stays pending.
        public var ignored: Set<IdentityHash>
        /// A local refusal to show ("You're already friends with Ada.").
        public var refusal: String?
        public var isShowingMyCode: Bool
        public var isShowingScanner: Bool
        /// Profiles opened from this tab, deepest last.
        public var path: StackState<ProfileFeature.State>
        /// People I blocked (set by the parent). Our friendship records stay held, but the book
        /// leaves the pair out while the block lasts: no request from them, none from me shown as
        /// Sent, and no friendship (blocking unfriends first). Unblocking folds the pair back in as
        /// it stands: a request still pending shows again; an ended friendship stays ended.
        public var blocked: Set<IdentityHash> = []

        public init(
            me: IdentityHash,
            myPublicKey: Data? = nil,
            records: [RecordEnvelope] = [],
            ignored: Set<IdentityHash> = [],
            refusal: String? = nil,
            isShowingMyCode: Bool = false,
            isShowingScanner: Bool = false,
            path: StackState<ProfileFeature.State> = StackState()
        ) {
            self.me = me
            myContact = myPublicKey.flatMap { ContactID(publicKey: $0) }.flatMap { $0.identity == me ? $0 : nil }
            book = FriendBook(me: me)
            people = People()
            circles = CircleBook()
            friendshipRecords = RecordSet()
            self.ignored = ignored
            self.refusal = refusal
            self.isShowingMyCode = isShowingMyCode
            self.isShowingScanner = isShowingScanner
            self.path = path
            _ = fold(records)
        }

        /// Pending requests to me that I have not ignored, newest first.
        public var visibleIncoming: [IdentityHash] {
            book.incoming.filter { !ignored.contains($0) }
        }

        /// My friends, by name (then ID).
        public var sortedFriends: [IdentityHash] {
            sortedByName(book.friends)
        }

        /// The id of my Friends circle.
        public var friendsCircleID: CircleID { FriendsCircle.id(of: me) }

        /// The revision of the newest roster of my Friends circle I hold; 0 if none.
        public var friendsRosterRevision: UInt64 {
            myFriendsCircle?.revision ?? 0
        }

        var myFriendsCircle: Circle? {
            guard let circle = circles.circles[friendsCircleID], circle.owner == me, circle.kind == .friends
            else { return nil }
            return circle
        }

        /// `person`'s friends list when I can read it: mine from my book; anyone else's from the
        /// newest roster I hold of their Friends circle, without them, and only while that roster
        /// lists me. A roster that removes me still reaches me (so I learn of the removal); it must
        /// not show me the list I just lost.
        public func friendsList(of person: IdentityHash) -> [IdentityHash]? {
            if person == me { return sortedFriends }
            let id = FriendsCircle.id(of: person)
            guard let circle = circles.circles[id], circle.owner == person, circle.kind == .friends,
                  !circle.dissolved, circle.members.contains(me)
            else { return nil }
            return sortedByName(circle.members.subtracting([person]))
        }

        /// A profile screen for `person`, filled from what I hold.
        public func profileState(of person: IdentityHash) -> ProfileFeature.State {
            var profile = ProfileFeature.State(person: person, me: me)
            profile.refresh(
                profile: people.profile(of: person),
                profileIssuedAt: people.entries[person]?.issuedAt,
                status: book.status(of: person),
                friends: friendsList(of: person),
                people: people,
                isBlocked: blocked.contains(person))
            return profile
        }

        /// The book from the friendship records I hold, leaving out pairs with blocked people.
        /// Returns true if `book.friends` changed.
        @discardableResult
        mutating func rebuildBook() -> Bool {
            let before = book.friends
            let blocked = self.blocked
            let me = self.me
            let records = friendshipRecords.all.filter { record in
                guard let parties = record.scope.parties else { return true }
                let other = parties.low == me ? parties.high : parties.low
                return !blocked.contains(other)
            }
            book = FriendBook.rebuild(me: me, from: records)
            return book.friends != before
        }

        func sortedByName(_ ids: Set<IdentityHash>) -> [IdentityHash] {
            ids.map { (id: $0, name: people.name(of: $0).lowercased()) }
                .sorted { $0.name != $1.name ? $0.name < $1.name : $0.id < $1.id }
                .map(\.id)
        }

        /// Folds records in. Returns true if `book.friends` changed.
        @discardableResult
        mutating func fold(_ records: [RecordEnvelope]) -> Bool {
            var friendshipChanged = false
            var profiles: [RecordEnvelope] = []
            for envelope in records {
                switch envelope.kind {
                case .friendRequest, .friendAccept, .unfriend:
                    guard let parties = envelope.scope.parties, parties.low == me || parties.high == me else { continue }
                    if friendshipRecords.insert(envelope) { friendshipChanged = true }
                case .roster:
                    if let roster = envelope.decode(RosterBody.self) { circles.apply(roster) }
                case .profile:
                    profiles.append(envelope)
                default:
                    continue
                }
            }
            people.add(profiles)
            guard friendshipChanged else { return false }
            return rebuildBook()
        }
    }

    public enum Action: BindableAction {
        case binding(BindingAction<State>)
        case sendRequest(RequestTarget)
        case accept(IdentityHash)
        case ignore(IdentityHash)
        case unfriend(IdentityHash)
        case recordsStored([RecordEnvelope])
        case myCodeTapped
        case scanTapped
        /// The scanner (or paste field) produced this text.
        case codeScanned(String)
        case openProfile(IdentityHash)
        case refusalDismissed
        /// The people I blocked now (from the parent).
        case blockedChanged(Set<IdentityHash>)
        case path(StackActionOf<ProfileFeature>)
        case delegate(Delegate)

        @CasePathable
        public enum Delegate: Equatable {
            /// Store this record and send it to its audience.
            case publish(RecordEnvelope)
            /// My set of mutual friends changed to this.
            case friendsChanged(Set<IdentityHash>)
            /// A scanned code gave this person's public key; the mesh may need it to reach them
            /// before they announce.
            case contactLearned(ContactID)
            /// The scanner read a public group's code: the parent's Groups tab shows it as an
            /// invitation.
            case groupLinkScanned(GroupLink)
        }
    }

    /// Who a request goes to: a scanned code (identity and key) or a person picked from a list.
    public enum RequestTarget: Equatable, Sendable {
        case contact(ContactID)
        case identity(IdentityHash)

        public var identity: IdentityHash {
            switch self {
            case let .contact(contact): return contact.identity
            case let .identity(identity): return identity
            }
        }
    }

    public static let ownCodeMessage = "That's your own code."
    public static let selfRequestMessage = "You can't send a friend request to yourself."
    public static let signingFailedMessage = "The record could not be signed."

    /// The most friends I can have: my Friends roster holds at most `CircleBook.maxMembers` people,
    /// me included.
    public static let maxFriends = CircleBook.maxMembers - 1
    public static let friendsLimitMessage =
        "You already have \(maxFriends) friends, the most a Friends circle holds. Unfriend someone to add another."

    public static func alreadyFriendsMessage(_ name: String) -> String {
        "You're already friends with \(name)."
    }

    public static func alreadyRequestedMessage(_ name: String) -> String {
        "You've already sent \(name) a friend request."
    }

    public static func blockedMessage(_ name: String) -> String {
        "You blocked \(name). Unblock them on their profile first."
    }

    /// The scanner's check: nil to accept `payload`, else the caption to show while scanning on.
    public static func scanCheck(_ payload: String, me: IdentityHash) -> String? {
        // A public group's code (checked: its id derives from owner and nonce) is accepted too.
        if GroupLink.parse(payload) != nil { return nil }
        switch ContactID.parse(payload) {
        case let .failure(error):
            return error.message
        case let .success(contact):
            return contact.identity == me ? ownCodeMessage : nil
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
                return .none

            case let .sendRequest(target):
                return request(target, &state)

            case let .accept(other):
                return accept(other, &state)

            case let .ignore(other):
                guard state.book.status(of: other) == .requestedByThem else { return .none }
                state.ignored.insert(other)
                return .none

            case let .unfriend(other):
                return unfriend(other, &state)

            case let .recordsStored(records):
                let changed = state.fold(records)
                refreshProfiles(&state)
                return changed ? friendsChanged(&state) : .none

            case .myCodeTapped:
                state.isShowingMyCode = true
                return .none

            case .scanTapped:
                state.isShowingScanner = true
                return .none

            case let .codeScanned(payload):
                state.isShowingScanner = false
                if let link = GroupLink.parse(payload) {
                    return .send(.delegate(.groupLinkScanned(link)))
                }
                switch ContactID.parse(payload) {
                case let .failure(error):
                    state.refusal = error.message
                    return .none
                case let .success(contact):
                    guard contact.identity != state.me else {
                        state.refusal = Self.ownCodeMessage
                        return .none
                    }
                    return request(.contact(contact), &state)
                }

            case let .openProfile(person):
                state.path.append(state.profileState(of: person))
                return .none

            case .refusalDismissed:
                state.refusal = nil
                return .none

            case let .blockedChanged(blocked):
                guard blocked != state.blocked else { return .none }
                state.blocked = blocked
                let changed = state.rebuildBook()
                refreshProfiles(&state)
                return changed ? friendsChanged(&state) : .none

            case let .path(.element(id: _, action: .delegate(delegate))):
                switch delegate {
                case let .publish(envelope):
                    state.fold([envelope])
                    refreshProfiles(&state)
                    return .send(.delegate(.publish(envelope)))
                case let .sendRequest(other):
                    return request(.identity(other), &state)
                case let .accept(other):
                    return accept(other, &state)
                case let .unfriend(other):
                    return unfriend(other, &state)
                case let .openProfile(person):
                    state.path.append(state.profileState(of: person))
                    return .none
                case .block, .unblock:
                    // The parent owns the block list; it unfriends through `unfriend` first.
                    return .none
                case .joinGroup:
                    // The parent's Groups tab carries out a join from a profile's group card.
                    return .none
                case .postsVisible, .openPhoto:
                    // The parent owns photos (what to fetch, the viewer); it reads these here.
                    return .none
                }

            case .path:
                return .none

            case .delegate:
                return .none
            }
        }
        .forEach(\.path, action: \.path) {
            ProfileFeature()
        }
    }

    // MARK: - Writing records

    private func request(_ target: RequestTarget, _ state: inout State) -> Effect<Action> {
        let other = target.identity
        guard other != state.me else {
            state.refusal = Self.selfRequestMessage
            return .none
        }
        guard !state.blocked.contains(other) else {
            state.refusal = Self.blockedMessage(state.people.name(of: other))
            return .none
        }
        switch state.book.status(of: other) {
        case .friends:
            state.refusal = Self.alreadyFriendsMessage(state.people.name(of: other))
            return .none
        case .requestedByMe:
            state.refusal = Self.alreadyRequestedMessage(state.people.name(of: other))
            return .none
        case .requestedByThem:
            // They asked first: answering is accepting.
            return learned(target).concatenate(with: accept(other, &state))
        case .none:
            guard state.book.friends.count < Self.maxFriends else {
                state.refusal = Self.friendsLimitMessage
                return .none
            }
            state.ignored.remove(other)
            return learned(target).concatenate(
                with: write(FriendRequestBody(to: other), kind: .friendRequest, with: other, &state))
        }
    }

    private func learned(_ target: RequestTarget) -> Effect<Action> {
        guard case let .contact(contact) = target else { return .none }
        return .send(.delegate(.contactLearned(contact)))
    }

    private func accept(_ other: IdentityHash, _ state: inout State) -> Effect<Action> {
        guard state.book.status(of: other) == .requestedByThem else { return .none }
        guard state.book.friends.count < Self.maxFriends else {
            state.refusal = Self.friendsLimitMessage
            return .none
        }
        state.ignored.remove(other)
        return write(FriendAcceptBody(to: other), kind: .friendAccept, with: other, &state)
    }

    private func unfriend(_ other: IdentityHash, _ state: inout State) -> Effect<Action> {
        guard state.book.status(of: other) == .friends else { return .none }
        return write(UnfriendBody(to: other), kind: .unfriend, with: other, &state)
    }

    /// Signs a friendship record in `direct(me, other)`, folds it in, publishes it, and follows it
    /// with a new roster if my friends changed.
    private func write<Body: Codable & Equatable & Sendable>(
        _ body: Body, kind: RecordKind, with other: IdentityHash, _ state: inout State
    ) -> Effect<Action> {
        // The fold orders a pair's records by `issuedAt`: an accept or unfriend stamped before the
        // record it answers (a clock behind theirs) would not count, so stamp after the pair's last.
        let latest = state.friendshipRecords.all
            .filter { $0.scope == .direct(state.me, other) }
            .map(\.issuedAt)
            .max()
        let issuedAt = max(nowMillis, latest.map { $0 + 1 } ?? 0)
        guard let envelope = sign(body, kind: kind, scope: .direct(state.me, other), issuedAt: issuedAt) else {
            state.refusal = Self.signingFailedMessage
            return .none
        }
        let changed = state.fold([envelope])
        refreshProfiles(&state)
        let published = Effect<Action>.send(.delegate(.publish(envelope)))
        return changed ? published.concatenate(with: friendsChanged(&state)) : published
    }

    /// Publishes a new Friends roster if the newest one I hold does not already list exactly my
    /// friends and me, then reports the new friend set.
    private func friendsChanged(_ state: inout State) -> Effect<Action> {
        let friends = state.book.friends
        let reported = Effect<Action>.send(.delegate(.friendsChanged(friends)))
        let members = friends.union([state.me])
        guard state.myFriendsCircle?.members != members else { return reported }
        // Over the cap (an answer to a request I sent before reaching it): a roster that large would
        // be refused by every reader, so publish none and say so.
        guard members.count <= CircleBook.maxMembers else {
            state.refusal = Self.friendsLimitMessage
            return reported
        }
        guard let envelope = writeRoster(members, &state) else { return reported }
        return Effect<Action>.send(.delegate(.publish(envelope))).concatenate(with: reported)
    }

    /// My first Friends roster, signed and folded in, when I hold none; nil when I already do. A
    /// record in my Friends circle is refused until its roster is known, and the roster is
    /// otherwise written only when my friends change, so someone with no friends yet has none. The
    /// parent publishes it before my first Friends post.
    func firstRoster(_ state: inout State) -> RecordEnvelope? {
        guard state.myFriendsCircle == nil else { return nil }
        let members = state.book.friends.union([state.me])
        guard members.count <= CircleBook.maxMembers else { return nil }
        return writeRoster(members, &state)
    }

    /// Signs the next revision of my Friends roster with `members` and folds it in; nil, with the
    /// refusal shown, when it could not be signed.
    private func writeRoster(_ members: Set<IdentityHash>, _ state: inout State) -> RecordEnvelope? {
        let roster = RosterBody(
            circle: state.friendsCircleID,
            kind: .friends,
            name: FriendsCircle.name,
            members: members.sorted(),
            revision: state.friendsRosterRevision + 1)
        guard let envelope = sign(roster, kind: .roster, scope: .circle(state.friendsCircleID), issuedAt: nowMillis)
        else {
            state.refusal = Self.signingFailedMessage
            return nil
        }
        state.fold([envelope])
        refreshProfiles(&state)
        return envelope
    }

    private func sign<Body: Codable & Equatable & Sendable>(
        _ body: Body, kind: RecordKind, scope: Scope, issuedAt: UInt64
    ) -> RecordEnvelope? {
        guard let record = try? signer.sign(body, kind: kind, scope: scope, issuedAt: issuedAt) else { return nil }
        return RecordEnvelope(record)
    }

    private var nowMillis: UInt64 {
        UInt64(max(0, now.timeIntervalSince1970 * 1000))
    }

    /// Keeps every open profile in step with the book, names, profiles and rosters.
    private func refreshProfiles(_ state: inout State) {
        for id in state.path.ids {
            guard let person = state.path[id: id]?.person else { continue }
            let fresh = state.profileState(of: person)
            state.path[id: id]?.refresh(
                profile: fresh.profile,
                profileIssuedAt: fresh.profileIssuedAt,
                status: fresh.status,
                friends: fresh.friends,
                people: fresh.people,
                isBlocked: fresh.isBlocked)
        }
    }
}

/// Records keyed by id. Two sets are equal when they hold the same ids: a record's id is the hash
/// of everything it says, so two envelopes with one id differ at most in their (equally valid)
/// signature bytes, which Ed25519 signing randomizes.
public struct RecordSet: Equatable, Sendable {
    public private(set) var byID: [RecordID: RecordEnvelope] = [:]

    public init(_ records: [RecordEnvelope] = []) {
        for record in records { insert(record) }
    }

    /// Returns false if a record with this id was already held.
    @discardableResult
    public mutating func insert(_ record: RecordEnvelope) -> Bool {
        guard byID[record.id] == nil else { return false }
        byID[record.id] = record
        return true
    }

    public var all: [RecordEnvelope] { Array(byID.values) }

    public static func == (lhs: RecordSet, rhs: RecordSet) -> Bool {
        Set(lhs.byID.keys) == Set(rhs.byID.keys)
    }
}

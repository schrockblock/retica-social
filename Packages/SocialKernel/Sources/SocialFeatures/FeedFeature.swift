import Foundation
import ComposableArchitecture
import SocialKernel
import SocialNotify

/// A stored record and the moment this device received it (milliseconds since 1970).
public struct ReceivedRecord: Equatable, Sendable {
    public var envelope: RecordEnvelope
    public var receivedAt: UInt64

    public init(_ envelope: RecordEnvelope, receivedAt: UInt64) {
        self.envelope = envelope
        self.receivedAt = receivedAt
    }
}

/// The audience badge on a post: "Public", "Friends" or the circle's name.
public enum AudienceBadge {
    public static func label(for scope: SocialKernel.Scope, author: IdentityHash,
                             circleNames: [CircleID: String]) -> String {
        switch scope {
        case .publicLog:
            return "Public"
        case let .circle(id):
            if id == FriendsCircle.id(of: author) { return FriendsCircle.name }
            return circleNames[id] ?? "Circle"
        case .direct:
            return "Private"
        }
    }
}

/// The feed tab: the composer, then every post I may read, newest first.
///
/// The items are a pure fold (`FeedFold.items`) over the post, comment, reaction, retract, rsvp
/// and eventEdit records the parent hands in with `recordsStored`, filtered by the scopes the
/// parent says I can read (`readable`). Public logs and my own Friends circle are always readable.
/// Whatever I publish here is merged into the fold at once and handed up as `delegate(.publish)`.
///
/// Events: a card's answer buttons send `answerTapped` (`EventAnswering`; my first answer ever on
/// a Public event or one in a public group asks first, `publicAnswerAlert`). "Coming up" is `State.upcoming(now:calendar:)`;
/// its row sends `comingUpTapped`, and a row of the list `postTapped`.
@Reducer
public struct FeedFeature {
    @ObservableState
    public struct State: Equatable {
        public var me: IdentityHash
        public var items: IdentifiedArrayOf<FeedItem>
        public var people: People
        /// Circle scopes I can read besides public logs and my own Friends circle.
        public var readable: Set<SocialKernel.Scope>
        /// Names of the group circles I know, for audience badges.
        public var circleNames: [CircleID: String]
        /// The names of the public groups among them: an event in one asks before my first answer,
        /// as a Public event does.
        public var openGroups: [CircleID: String]
        /// The raw material of the fold: `foldedKinds` records by id.
        public var records: [RecordID: ReceivedRecord]
        public var composer: ComposerFeature.State
        @Presents public var detail: PostDetailFeature.State?
        /// People I blocked (set by the parent). Their records stay in `records` and are left out of
        /// the fold: no post, comment or reaction of theirs shows until I unblock them.
        public var blocked: Set<IdentityHash> = []
        /// Standing bans per public group (set by the parent): a banned author's records in that
        /// group are left out of the fold, as a blocked author's are everywhere.
        public var banned: [CircleID: Set<IdentityHash>] = [:]
        /// Words I hide (set by the parent): other people's posts and comments with one are left out.
        public var hiddenWords = HiddenWords()
        /// The question before my first answer ever on a Public event.
        @Presents public var publicAnswerAlert: AlertState<PublicAnswerAlert>?
        /// I said yes to that question on this device.
        @Shared(.publicEventAnswersAgreed) public var publicAnswersAgreed: Bool
        /// The "Coming up" list is open (from the row at the top of the feed). Its rows send
        /// `postTapped`.
        public var showsUpcoming = false

        public init(me: IdentityHash, people: People = People(), readable: Set<SocialKernel.Scope> = [],
                    groups: [Circle] = []) {
            self.me = me
            self.people = people
            self.readable = readable
            circleNames = Self.names(of: groups)
            openGroups = Self.names(of: groups.filter { $0.kind == .open })
            records = [:]
            items = []
            composer = ComposerFeature.State(me: me, groups: groups)
            detail = nil
        }

        static func names(of groups: [Circle]) -> [CircleID: String] {
            Dictionary(groups.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        }

        /// "What's on your mind, <name>?"
        public var prompt: String { "What's on your mind, \(people.name(of: me))?" }

        public func canRead(_ scope: SocialKernel.Scope) -> Bool {
            switch scope {
            case .publicLog:
                return true
            case .circle(let id) where id == FriendsCircle.id(of: me):
                return true
            default:
                return readable.contains(scope)
            }
        }

        public func audienceLabel(for item: FeedItem) -> String {
            AudienceBadge.label(for: item.scope, author: item.author, circleNames: circleNames)
        }

        /// "Coming up": the events in the feed neither cancelled nor over at `now`, soonest first
        /// (`FeedFold.upcoming`). The row at the top of the feed shows the first; none, no row.
        public func upcoming(now: Date, calendar: Calendar) -> [FeedItem] {
            FeedFold.upcoming(in: Array(items), now: now, calendar: calendar)
        }

        static let foldedKinds: Set<RecordKind> = [.post, .comment, .reaction, .retract, .rsvp, .eventEdit]

        /// Opens the post's page (a card, or its React button), with the comment field focused for
        /// the Comment button. A post no longer listed opens nothing.
        mutating func openPost(_ id: RecordID, focusComment: Bool) {
            guard let item = items[id: id] else { return }
            detail = PostDetailFeature.State(me: me, item: item, people: people, circleNames: circleNames,
                                             openGroups: openGroups, focusComment: focusComment)
        }

        mutating func merge(_ incoming: [ReceivedRecord]) {
            for record in incoming where Self.foldedKinds.contains(record.envelope.kind) {
                // A record seen twice keeps the earlier receipt, as the fold does.
                if let seen = records[record.envelope.id], seen.receivedAt <= record.receivedAt { continue }
                records[record.envelope.id] = record
            }
            people.add(incoming.map(\.envelope))
        }

        /// Takes out records of mine that were never stored, and whatever they did to the feed.
        mutating func drop(_ ids: Set<RecordID>) {
            for id in ids { records[id] = nil }
            refold()
        }

        mutating func refold() {
            let blocked = self.blocked
            let banned = self.banned
            let folded = FeedFold.items(
                me: me,
                records: records.values
                    .filter { record in
                        guard !blocked.contains(record.envelope.author) else { return false }
                        guard case let .circle(id) = record.envelope.scope else { return true }
                        return !(banned[id]?.contains(record.envelope.author) ?? false)
                    }
                    .map { ($0.envelope, receivedAt: $0.receivedAt) },
                canRead: { canRead($0) })
            items = IdentifiedArray(uniqueElements: FeedFold.hiding(hiddenWords, me: me, in: folded))
            guard let open = detail else { return }
            if let item = items[id: open.item.id] {
                var updated = open
                updated.item = item
                updated.people = people
                updated.circleNames = circleNames
                updated.openGroups = openGroups
                detail = updated
            } else {
                // Retracted, or no longer readable.
                detail = nil
            }
        }
    }

    public enum Action {
        case composer(ComposerFeature.Action)
        case detail(PresentationAction<PostDetailFeature.Action>)
        /// Records the store took in, with when they were received.
        case recordsStored([ReceivedRecord])
        /// The circle scopes I can read now. Posts in scopes no longer listed leave the feed.
        case readableChanged(Set<SocialKernel.Scope>)
        case peopleChanged(People)
        /// The group circles I belong to: audience menu entries and badge names.
        case groupsChanged([Circle])
        /// The people I blocked now: their posts, comments and reactions leave (or rejoin) the feed.
        case blockedChanged(Set<IdentityHash>)
        /// The standing bans of the public groups I hold: banned authors' records there leave the feed.
        case bannedChanged([CircleID: Set<IdentityHash>])
        /// The words I hide now: what contains one leaves (or rejoins) the feed.
        case hiddenWordsChanged(HiddenWords)
        case postTapped(RecordID)
        /// A card's Comment button: open the post's page with the comment field focused.
        case commentTapped(RecordID)
        case authorTapped(IdentityHash)
        case refreshPulled
        /// The posts on screen now (any order; the screen reports its photo posts).
        case postsVisible([RecordID])
        /// A photo in a feed card was tapped: the post, and which of its photos.
        case photoTapped(RecordID, index: Int)
        /// "I'm going" (`going`) or "Can't go" (`cantGo`) on a card's event. Tapping my current
        /// answer takes it back. Ignored for a cancelled or ended event (`EventAnswering`).
        case answerTapped(RecordID, RSVPBody.Answer)
        case publicAnswerAlert(PresentationAction<PublicAnswerAlert>)
        /// The "Coming up" row: open the list.
        case comingUpTapped
        /// The "Coming up" list was closed.
        case comingUpDismissed
        case delegate(Delegate)

        @CasePathable
        public enum Delegate: Equatable {
            /// A record I signed here (post, comment, reaction, retract, rsvp or eventEdit), to
            /// store and send.
            case publish(RecordEnvelope)
            /// Pull to refresh: ask everyone reachable for what I am missing.
            case catchUp
            case openProfile(IdentityHash)
            /// The photo posts on screen, in feed order, then the next `MediaLimits.prefetchBelow`
            /// photo posts below them: their screen-size photos are wanted. Never empty.
            case postsVisible([RecordID])
            /// Open the photo viewer on this post at this photo.
            case openPhoto(RecordID, index: Int)
        }
    }

    @Dependency(\.date.now) var now
    @Dependency(\.mediaLimits) var mediaLimits
    @Dependency(\.signer) var signer
    @Dependency(\.calendar) var calendar

    public init() {}

    public var body: some ReducerOf<Self> {
        ComposableArchitecture.Scope(state: \.composer, action: \.composer) {
            ComposerFeature()
        }
        Reduce { state, action in
            switch action {
            case let .composer(.delegate(.publish(envelope))),
                 let .detail(.presented(.delegate(.publish(envelope)))):
                state.merge([ReceivedRecord(envelope, receivedAt: nowMillis)])
                state.refold()
                return .send(.delegate(.publish(envelope)))

            case let .detail(.presented(.delegate(.openProfile(person)))):
                return .send(.delegate(.openProfile(person)))

            case let .detail(.presented(.delegate(.postsVisible(posts)))):
                return .send(.delegate(.postsVisible(posts)))

            case let .detail(.presented(.delegate(.openPhoto(post, index)))):
                return .send(.delegate(.openPhoto(post, index: index)))

            case .composer, .detail:
                return .none

            case let .postsVisible(visible):
                let posts = FeedFold.photoPosts(visible: Set(visible), in: Array(state.items),
                                                prefetchBelow: mediaLimits.prefetchBelow)
                return posts.isEmpty ? .none : .send(.delegate(.postsVisible(posts)))

            case let .photoTapped(post, index):
                guard let item = state.items[id: post], item.media.indices.contains(index) else { return .none }
                return .send(.delegate(.openPhoto(post, index: index)))

            case let .recordsStored(records):
                state.merge(records)
                state.refold()
                return .none

            case let .readableChanged(readable):
                state.readable = readable
                state.refold()
                return .none

            case let .peopleChanged(people):
                state.people = people
                state.detail?.people = people
                return .none

            case let .groupsChanged(groups):
                let names = State.names(of: groups)
                state.circleNames = names
                state.detail?.circleNames = names
                let open = State.names(of: groups.filter { $0.kind == .open })
                state.openGroups = open
                state.detail?.openGroups = open
                return .send(.composer(.groupsChanged(groups)))

            case let .blockedChanged(blocked):
                guard blocked != state.blocked else { return .none }
                state.blocked = blocked
                state.refold()
                return .none

            case let .bannedChanged(banned):
                guard banned != state.banned else { return .none }
                state.banned = banned
                state.refold()
                return .none

            case let .hiddenWordsChanged(words):
                guard words != state.hiddenWords else { return .none }
                state.hiddenWords = words
                state.refold()
                return .none

            case let .postTapped(id):
                state.openPost(id, focusComment: false)
                return .none

            case let .commentTapped(id):
                state.openPost(id, focusComment: true)
                return .none

            case let .authorTapped(person):
                return .send(.delegate(.openProfile(person)))

            case .refreshPulled:
                return .send(.delegate(.catchUp))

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

            case .comingUpTapped:
                state.showsUpcoming = true
                return .none

            case .comingUpDismissed:
                state.showsUpcoming = false
                return .none

            case .delegate:
                return .none
            }
        }
        .ifLet(\.$detail, action: \.detail) {
            PostDetailFeature()
        }
        .ifLet(\.$publicAnswerAlert, action: \.publicAnswerAlert)
    }

    private var nowMillis: UInt64 { UInt64(max(0, now.timeIntervalSince1970 * 1000)) }

    /// Signs my answer in the post's scope, shows it at once and hands it up. Nothing if it
    /// cannot be signed.
    private func publishAnswer(_ body: RSVPBody, in scope: SocialKernel.Scope,
                               _ state: inout State) -> Effect<Action> {
        guard let envelope = EventAnswering.sign(body, in: scope, signer: signer, at: nowMillis) else {
            return .none
        }
        state.merge([ReceivedRecord(envelope, receivedAt: nowMillis)])
        state.refold()
        return .send(.delegate(.publish(envelope)))
    }
}

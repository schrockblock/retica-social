import Foundation
import CryptoKit
import ComposableArchitecture
import SocialKernel
import SocialStore

/// Who a published record goes to.
public enum Recipients {
    /// - `publicLog`: mine, my friends (followers are a later plan). Someone else's, where I can only
    ///   answer a post: its owner and, when I am their friend and so hold their Friends roster, their
    ///   other friends.
    /// - `direct`: the other party.
    /// - `circle`: its participants (`CircleBook.participants(of:)`: the roster's members, or for an
    ///   `open` circle everyone joined and not banned); a `roster` record also goes to the members
    ///   it removes, so they learn of it. `book` is the book BEFORE the record is applied.
    /// - An `open` circle above `limits.largeAbove` participants: only `Spread.seeds`, the
    ///   `interested` participants first (`Interest.of`). Every other circle is sent to everyone.
    /// Never me; sorted (seeds: in seed order), no duplicates.
    public static func of(_ record: RecordEnvelope, me: IdentityHash, book: CircleBook,
                          friends: Set<IdentityHash>, interested: [IdentityHash] = [],
                          limits: SpreadLimits = .standard) -> [IdentityHash] {
        var out: Set<IdentityHash>
        switch record.scope {
        case let .publicLog(owner) where owner != me:
            let theirFriends = book.participants(of: FriendsCircle.id(of: owner))
            out = theirFriends.contains(me) ? theirFriends : []
            out.insert(owner)
        case .publicLog:
            out = friends
        case .direct:
            guard let parties = record.scope.parties else { return [] }
            out = [parties.low, parties.high]
        case let .circle(id):
            out = book.participants(of: id)
            if record.kind == .roster, let roster = record.decode(RosterBody.self) {
                out.formUnion(roster.body.members)
            }
            var interested = interested
            if book.circles[id]?.kind == .open, record.kind == .roster || record.kind == .ban {
                // A charter or ban can let someone back in (a lifted ban; a demoted moderator's bans
                // stop counting): they are not participants in `book`, but must hear of it. In a
                // large circle they are seeded first. A ban also reaches the person it names.
                var after = book
                if let roster = record.decode(RosterBody.self) { after.apply(roster) } else { after.applyMembership(record) }
                var back = after.participants(of: id).subtracting(out)
                if record.kind == .ban, let target = record.decode(BanBody.self)?.body.member { back.insert(target) }
                back.remove(me)
                out.formUnion(back)
                interested = back.sorted() + interested.filter { !back.contains($0) }
            }
            if book.circles[id]?.kind == .open, Spread.isLarge(out.count, limits: limits) {
                return Spread.seeds(record: record.id, kind: record.kind, participants: out,
                                    interested: interested, me: me, limits: limits)
            }
        }
        out.remove(me)
        return out.sorted()
    }
}

/// Publishing, receiving, pulling and serving records under the one authorization rule
/// (`Authorization.mayRead` to serve, `Authorization.mayWrite` to accept). Adapted from Nbhd's
/// `MeshCoordinator` (nudge coalescing, retry timings, catch-up) and ReTiCAMsgr's
/// `GroupPostFiling` (records waiting for their roster, bounded).
///
/// Open circles (public groups) above `SpreadLimits.largeAbove` participants spread differently:
/// a publish goes to `Spread.seeds` only, and a first-time receiver forwards a recent record to
/// `Spread.forwardTargets` (best effort, never written to the outbox, at most
/// `forwardsPerAuthorPerHour` per author). A record whose author's `join` I lack is held while I ask
/// the peer it came from for that person's membership records (`SyncRequest.membersOf`).
@Reducer
public struct SyncFeature {
    /// How long nudges for one (scope, sender) coalesce into one pull.
    public static let nudgeCoalesceWindow: Duration = .milliseconds(300)
    /// Waits before the second and third pull attempts; after them, one other member is tried.
    public static let pullRetryBackoffs: [Duration] = [.seconds(1), .seconds(3)]
    /// The have-set window: a pull lists the ids I hold issued in the last 30 days.
    public static let haveWindowMilliseconds: UInt64 = 30 * 24 * 60 * 60 * 1000
    /// Records waiting for their roster (or, in an open circle, their author's `join`), at most;
    /// the oldest is dropped first.
    public static let maxHeld = 500
    /// Unanswered nudges about unknown circles kept for a retry, at most.
    public static let maxAwaitingRoster = 64
    /// The window `forwardsPerAuthorPerHour` counts over.
    public static let forwardWindowMilliseconds: UInt64 = 60 * 60 * 1000
    /// Record kinds that change who is in an open circle.
    static let membershipKinds: Set<RecordKind> = [.join, .leave, .ban]

    @ObservableState
    public struct State: Equatable {
        public var me: IdentityHash
        public var book: CircleBook
        /// Set by plan 4; empty until then.
        public var friends: Set<IdentityHash>
        /// Records that arrived before their circle's roster, or (open circle) before their author's
        /// `join`; bounded at `maxHeld`, oldest dropped.
        public var held: [RecordEnvelope]
        /// (scope, sender) pairs whose nudge coalescing window is open.
        public var pendingNudges: Set<NudgeKey> = []
        /// Nudges about a circle I do not know yet (it may be the roster that adds me) whose pull
        /// failed: the sender is the only one I know serves it, so it is asked again when it is
        /// next reachable. Bounded at `maxAwaitingRoster`, oldest dropped.
        public var awaitingRoster: [NudgeKey] = []
        /// Outbox rows proved delivered while this store runs. The row's delete is asynchronous, so
        /// this is what keeps a retry pass that starts right after the proof from resending it.
        /// Cleared past `maxOutboxSettled` (by then the deletes have long landed).
        public var outboxSettled: Set<OutboxKey> = []
        /// Rows handed to the mesh at publish while their recipient had no path, in publish order.
        /// The mesh keeps the newest `MeshClient.pathlessQueueDepth` per recipient and sends them
        /// when the path appears, so the recipient becoming reachable counts as their try.
        public var outboxQueued: [OutboxKey] = []
        /// Open circles I have started joining and am not yet a participant of: a nudge about one is
        /// plausible. Cleared when I become a participant.
        public var joining: Set<CircleID> = []
        /// When I forwarded each author's records in each circle (ms), the last hour only.
        public var forwardLog: [ForwardKey: [UInt64]] = [:]
        /// People whose membership records I asked for (`SyncRequest.membersOf`) and have not had
        /// an answer about yet, per circle.
        public var membersAsked: Set<ForwardKey> = []
        /// Open circles whose member list is being paged right now.
        public var paging: Set<CircleID> = []
        /// Open circles whose member list paging started and has not reached the end (it resumes at
        /// the next launch): the group page counts their members as "known".
        public var pagingUnfinished: Set<CircleID> = []
        /// Whether the reconcile timer runs (from the first reconcile that finds a large circle).
        public var reconcileTimerRunning = false
        /// Records I made that could not be stored, oldest first. Nothing in it was sent. Kept in
        /// memory only, until `retryUnsaved` or `dropUnsaved`.
        public var unsaved: [Unsaved] = []
        /// The stored rosters could not be read at launch (the book is empty until they are).
        public var bookLoadFailed = false
        /// `unsavedNoticeDelay` has passed since the last failure: the person may be told.
        public var unsavedNoticeDue = false

        public init(me: IdentityHash, book: CircleBook = CircleBook(), friends: Set<IdentityHash> = [],
                    held: [RecordEnvelope] = []) {
            self.me = me
            self.book = book
            self.friends = friends
            self.held = held
        }
    }

    /// A record I made that could not be stored.
    public struct Unsaved: Equatable, Sendable {
        public var record: RecordEnvelope
        /// The book as it was before the record was applied to it, which names who it goes to (a
        /// member a roster removes is still told). nil when the record was refused, not failed.
        public var before: CircleBook?

        public init(record: RecordEnvelope, before: CircleBook?) {
            self.record = record
            self.before = before
        }
    }

    /// How long after a failed save the person is told. Failures that come together make one notice,
    /// and whatever sheet or alert the save came from has closed (an alert raised while another is
    /// closing may never show).
    public static let unsavedNoticeDelay: Duration = .milliseconds(700)

    public struct NudgeKey: Hashable, Sendable {
        public var scope: SocialKernel.Scope
        public var sender: IdentityHash
    }

    /// One outbox row: a record I published and a recipient it is owed to.
    public struct OutboxKey: Hashable, Sendable {
        public var record: RecordID
        public var recipient: IdentityHash

        public init(record: RecordID, recipient: IdentityHash) {
            self.record = record
            self.recipient = recipient
        }
    }

    /// A person in one circle: the forward limit's counter key, and a pending `membersOf` ask.
    public struct ForwardKey: Hashable, Sendable {
        public var circle: CircleID
        public var author: IdentityHash

        public init(circle: CircleID, author: IdentityHash) {
            self.circle = circle
            self.author = author
        }
    }

    /// Proved rows remembered in state, at most.
    public static let maxOutboxSettled = 4096

    public enum Action: Sendable {
        /// Rebuild the book from the store, install the serve responder, subscribe to incoming.
        case start
        /// Store and fan out a record I authored.
        case publish(RecordEnvelope)
        case mesh(MeshEvent)
        case pullScope(SocialKernel.Scope, from: IdentityHash)
        /// Pull every scope I can read from a reachable member.
        case catchUp
        /// My mutual friends changed (plan 4's friendship fold sends this).
        case friendsChanged(Set<IdentityHash>)
        /// Store (and then send) everything in `unsaved` again, and read the book again if that failed.
        case retryUnsaved
        /// Forget everything in `unsaved`.
        case dropUnsaved
        /// I started joining this open circle: nudges about it are plausible until I am a participant.
        case joinStarted(CircleID)
        case delegate(Delegate)

        // Internal.
        case bookLoaded(CircleBook)
        case bookLoadFailed
        /// A record I published was refused, or the store could not take it. It was not sent.
        case publishFailed(Unsaved)
        case unsavedNoticeDue
        case nudgeWindowClosed(NudgeKey, record: RecordID)
        /// A pull answered: the server's reply for `scope`.
        case pulled(SyncReply, scope: SocialKernel.Scope, from: IdentityHash)
        /// A pull of `scope` reached nobody (the server, its retries, and one other member).
        case pullFailed(SocialKernel.Scope, from: IdentityHash)
        /// A publish handed these rows to the mesh while their recipient had no path.
        case outboxQueued([OutboxKey])
        /// `Outbox.reachableSettleDelay` after `peer` became reachable (nil: after the transport came
        /// online): retry its rows (every row); `flushed` are the ones the mesh held for `peer` and
        /// sent as the path appeared.
        case outboxRetry(IdentityHash?, flushed: [OutboxKey])
        /// Records of large open circles that were newly stored on first receipt (`from`: the peer
        /// they came from, when known): forward them.
        case forward([RecordEnvelope], from: IdentityHash?)
        /// The answer (nil: nobody answered) to a `membersOf` ask about `people` in `circle`.
        case membersPulled(SyncReply?, circle: CircleID, people: [IdentityHash], from: IdentityHash?)
        /// An open circle's membership records, read from the store, to apply to the book.
        case membershipLoaded(CircleID, [RecordEnvelope])
        /// Every `reconcileInterval` while running, at launch and when the transport comes online:
        /// pull each large open circle I am in from up to `reconcilePeers` reachable participants.
        case reconcile
        /// The mesh's event stream ended (it stopped): the reconcile timer stops with it.
        case incomingEnded
        /// One pull of `scope` from `from`, no retries (the reconcile timer's).
        case reconcilePull(SocialKernel.Scope, from: IdentityHash)
        /// Page through an open circle's member list from `from` (nil: a reachable participant),
        /// resuming at the saved cursor (`MemberPagingStore`).
        case pageMembers(CircleID, from: IdentityHash?)
        /// Paging `circle` stopped: `done` (read to the end), or its server became unreachable.
        case pagingStopped(CircleID, done: Bool)

        @CasePathable
        public enum Delegate: Equatable, Sendable {
            /// Newly stored records: verified and authorized.
            case stored([RecordEnvelope])
            /// The participants, bans or moderators of this open circle changed.
            case membershipChanged(CircleID)
            /// Thumbnail bytes that came with a pull (`SyncReply.blobs`), unverified. Sent after
            /// the `stored` for the records of the same reply, and before their `postStored`.
            case thumbsArrived([Data])
            /// A post with photos was newly stored; `from` is the peer it came from (nil: I
            /// published it, or it waited here for its roster).
            case postStored(RecordID, from: IdentityHash?)
            /// A post with photos that was newly stored came straight from its author and is one
            /// I forward (`isForwardable`): this phone is one of its first holders, so it fetches
            /// the `screen` size too. Sent after that post's `postStored`.
            case photoPostSeeded(RecordID)
        }
    }

    @Dependency(\.meshClient) var mesh
    @Dependency(\.recordStore) var recordStore
    @Dependency(\.outboxStore) var outbox
    @Dependency(\.continuousClock) var clock
    @Dependency(\.date.now) var now
    @Dependency(\.spreadLimits) var limits
    @Dependency(\.memberPagingStore) var paging
    @Dependency(\.blobStore) var blobStore
    @Dependency(\.blockedPeople) var blockedPeople
    @Dependency(\.mediaLimits) var mediaLimits

    /// Ids asked for in one `want` request, at most.
    public static let maxWant = 500

    private enum CancelID { case incoming, reconcileTimer, unsavedNotice }

    public init() {}

    public var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {
            case .start:
                state.reconcileTimerRunning = false
                return .merge(
                    loadBook(),
                    .run { [mesh, recordStore, outbox, limits, blobStore, blockedPeople, mediaLimits] _ in
                        await mesh.serve { request, requester in
                            await Self.respond(to: request, requester: requester, store: recordStore, outbox: outbox,
                                               limits: limits, blobs: blobStore, blocked: blockedPeople.current,
                                               thumb: mediaLimits.thumb.name)
                        }
                    },
                    // A restart starts the reconcile timer afresh (at the launch reconcile).
                    .cancel(id: CancelID.reconcileTimer),
                    .run { [mesh] send in
                        for await event in mesh.incoming() {
                            await send(.mesh(event))
                        }
                        await send(.incomingEnded)
                    }
                    .cancellable(id: CancelID.incoming, cancelInFlight: true),
                    // Launch: whatever the last run left owed goes again (nothing it sent is still
                    // waiting in memory, so the retry gap does not apply).
                    outboxPass(state, launch: true)
                )

            case .bookLoadFailed:
                state.bookLoadFailed = true
                return noticeUnsaved()

            case let .publishFailed(unsaved):
                state.unsaved.append(unsaved)
                return noticeUnsaved()

            case .unsavedNoticeDue:
                state.unsavedNoticeDue = true
                return .none

            case .retryUnsaved:
                let waiting = state.unsaved
                state.unsaved = []
                state.unsavedNoticeDue = false
                var effects: [Effect<Action>] = waiting.map { unsaved in
                    // A refused record is judged again; a failed one was already applied to the book.
                    guard let before = unsaved.before else { return .send(.publish(unsaved.record)) }
                    return saveAndSend(unsaved.record, before: before, state)
                }
                if state.bookLoadFailed {
                    state.bookLoadFailed = false
                    effects.insert(loadBook(), at: 0)
                }
                return .concatenate(effects)

            case .dropUnsaved:
                state.unsaved = []
                // With the book still unread, the next record for a circle is unsaved at once.
                state.unsavedNoticeDue = state.bookLoadFailed
                return .none

            case let .bookLoaded(loaded):
                state.bookLoadFailed = false
                // A roster applied while the store was loading is kept when it is newer.
                let newer = state.book.circles.filter { id, circle in
                    loaded.circles[id] == nil || circle.revision > (loaded.circles[id]?.revision ?? 0)
                }
                var reload: [CircleID] = []
                if newer.isEmpty {
                    state.book = loaded
                } else {
                    var circles = loaded.circles
                    for (id, circle) in newer { circles[id] = circle }
                    state.book = CircleBook(circles: circles)
                    // A book assembled from circles holds no membership: read it again.
                    reload = circles.values.filter { $0.kind == .open }.map(\.id).sorted()
                }
                clearJoining(&state)
                let filed = fileHeld(&state, circles: Set(state.book.circles.keys))
                // Launch: reconcile large circles once, and resume member paging left unfinished.
                let resume: Effect<Action> = .run { [paging] send in
                    for id in (try? await paging.unfinished()) ?? [] {
                        await send(.pageMembers(id, from: nil))
                    }
                }
                return .merge([store(filed, state), .send(.reconcile), resume] + reload.map(loadMembership))

            case let .membershipLoaded(id, records):
                var changed = false
                for record in records where state.book.applyMembership(record) { changed = true }
                clearJoining(&state)
                guard changed else { return .none }
                let filed = fileHeld(&state, circles: [id])
                return .merge(store(filed, state), .send(.delegate(.membershipChanged(id))))

            case let .publish(record):
                guard Authorization.mayWrite(record, book: state.book) else {
                    return .send(.publishFailed(Unsaved(record: record, before: nil)))
                }
                let before = state.book
                var changedOpen: [CircleID] = []
                if record.kind == .roster, let roster = record.decode(RosterBody.self) {
                    if state.book.apply(roster), state.book.circles[roster.body.circle]?.kind == .open {
                        changedOpen.append(roster.body.circle)
                    }
                } else if Self.membershipKinds.contains(record.kind), case let .circle(id) = record.scope,
                          state.book.applyMembership(record) {
                    changedOpen.append(id)
                }
                clearJoining(&state)
                return .merge(
                    saveAndSend(record, before: before, state),
                    .merge(changedOpen.map { .send(.delegate(.membershipChanged($0))) })
                )

            case let .outboxQueued(keys):
                state.outboxQueued += keys.filter { !state.outboxSettled.contains($0) }
                return .none

            case let .mesh(.delivered(id, recipient)):
                let key = OutboxKey(record: id, recipient: recipient)
                if state.outboxSettled.count >= Self.maxOutboxSettled { state.outboxSettled = [] }
                state.outboxSettled.insert(key)
                state.outboxQueued.removeAll { $0 == key }
                return .run { [outbox] _ in try? await outbox.settle([id], recipient) }

            case let .mesh(.recordReceived(bytes, from)):
                guard let record = RecordEnvelope(verifying: bytes) else { return .none }
                return accept([record], from: from, &state)

            case let .mesh(.nudged(scope, id, kind, sender)):
                guard sender != state.me,
                      !state.held.contains(where: { $0.id == id }),
                      Self.nudgeIsPlausible(scope: scope, kind: kind, sender: sender, me: state.me,
                                            book: state.book, joining: state.joining)
                else { return .none }
                let key = NudgeKey(scope: scope, sender: sender)
                guard state.pendingNudges.insert(key).inserted else { return .none }
                return .run { [clock] send in
                    try await clock.sleep(for: Self.nudgeCoalesceWindow)
                    await send(.nudgeWindowClosed(key, record: id))
                }

            case let .nudgeWindowClosed(key, id):
                state.pendingNudges.remove(key)
                return .run { [recordStore] send in
                    // Already stored (it arrived another way meanwhile): nothing to pull.
                    if case .some(.some) = try? await recordStore.record(id) { return }
                    await send(.pullScope(key.scope, from: key.sender))
                }

            case let .mesh(.peerReachable(peer)):
                var scopes = Self.sharedScopes(with: peer, state: state, limits: limits)
                // A circle they nudged me about while unreachable: ask again now.
                for key in state.awaitingRoster where key.sender == peer && !scopes.contains(key.scope) {
                    scopes.append(key.scope)
                }
                // What the mesh held for them while they had no path goes now: count it as a try.
                let held = state.outboxQueued.filter { $0.recipient == peer }
                state.outboxQueued.removeAll { $0.recipient == peer }
                let flushed = Array(held.suffix(MeshClient.pathlessQueueDepth))
                return .merge(scopes.map { .send(.pullScope($0, from: peer)) }
                              + [scheduleOutboxRetry(peer: peer, flushed: flushed)])

            case let .outboxRetry(peer, flushed):
                return outboxPass(state, launch: false, peer: peer, flushed: flushed)

            case .mesh(.peerLost):
                return .none

            case .mesh(.transportOnline):
                return .merge(.send(.catchUp), .send(.reconcile), scheduleOutboxRetry(peer: nil, flushed: []))

            case .catchUp:
                // Large open circles are left to the reconcile timer.
                let book = state.book
                let targets = Self.readableScopes(state)
                    .filter { !Self.isLargeOpen($0, book: book, limits: limits) }
                    .map { scope in (scope, Self.servers(of: scope, state: state)) }
                    + state.awaitingRoster.map { ($0.scope, [$0.sender]) }
                return .run { [mesh] send in
                    for (scope, servers) in targets {
                        for server in servers where await mesh.hasPath(server) {
                            await send(.pullScope(scope, from: server))
                            break
                        }
                    }
                }

            case let .pullScope(scope, server):
                let others = Self.servers(of: scope, state: state).filter { $0 != server }
                let since = haveSince()
                let digests = Self.isOpen(scope, book: state.book)
                return .run { [mesh, recordStore, clock, limits] send in
                    let request = await Self.pullRequest(scope: scope, since: since, digests: digests,
                                                         limits: limits, store: recordStore)
                    var delays: [Duration?] = [nil] + Self.pullRetryBackoffs.map(Optional.some)
                    while !delays.isEmpty {
                        if let delay = delays.removeFirst() { try await clock.sleep(for: delay) }
                        if let reply = try? await mesh.pull(request, server) {
                            await send(.pulled(reply, scope: scope, from: server))
                            return
                        }
                    }
                    // The server stayed unreachable: try one other member that has a path.
                    for other in others where await mesh.hasPath(other) {
                        if let reply = try? await mesh.pull(request, other) {
                            await send(.pulled(reply, scope: scope, from: other))
                            return
                        }
                        break
                    }
                    await send(.pullFailed(scope, from: server))
                }

            case let .pulled(reply, scope, server):
                let records = reply.records
                    .compactMap(RecordEnvelope.init(verifying:))
                    .filter { $0.scope == scope }
                // Answered: whatever it held is in; nothing more to wait for from anyone.
                state.awaitingRoster.removeAll { $0.scope == scope }
                var effects = [accept(records, from: server, thumbs: reply.blobs ?? [], &state)]
                // A digest answer: fetch the ids of the differing days I lack.
                if let differing = reply.differing, !differing.isEmpty {
                    effects.append(fetchDiffering(differing, scope: scope, from: server))
                }
                // The circle I am joining answered: page its members from the same peer.
                if case let .circle(id) = scope, state.joining.contains(id), state.book.circles[id]?.kind == .open {
                    effects.append(.send(.pageMembers(id, from: server)))
                }
                return .merge(effects)

            case let .pullFailed(scope, server):
                guard case let .circle(id) = scope, state.book.circles[id] == nil else { return .none }
                let key = NudgeKey(scope: scope, sender: server)
                guard !state.awaitingRoster.contains(key) else { return .none }
                state.awaitingRoster.append(key)
                if state.awaitingRoster.count > Self.maxAwaitingRoster {
                    state.awaitingRoster.removeFirst(state.awaitingRoster.count - Self.maxAwaitingRoster)
                }
                return .none

            case let .forward(records, from):
                return forward(records, from: from, &state)

            case let .membersPulled(reply, circle, people, server):
                for person in people { state.membersAsked.remove(ForwardKey(circle: circle, author: person)) }
                guard let reply else { return .none }
                let records = reply.records
                    .compactMap(RecordEnvelope.init(verifying:))
                    .filter { $0.scope == .circle(circle) }
                return accept(records, from: server, &state)

            case .reconcile:
                let interval = Self.millis(limits.reconcileInterval)
                let number = Self.millis(now) / max(interval, 1)
                let me = state.me
                let targets: [(SocialKernel.Scope, [IdentityHash])] = state.book.circles(containing: me)
                    .filter { Self.isLargeOpen(.circle($0.id), book: state.book, limits: limits) }
                    .map { circle in
                        let others = state.book.participants(of: circle.id).subtracting([me])
                        return (.circle(circle.id), Self.reconcileOrder(others, me: me, interval: number))
                    }
                guard !targets.isEmpty else { return .none }
                let peers = limits.reconcilePeers
                let pulls: Effect<Action> = .run { [mesh] send in
                    for (scope, ordered) in targets {
                        var picked = 0
                        for member in ordered where picked < peers {
                            guard await mesh.hasPath(member) else { continue }
                            picked += 1
                            await send(.reconcilePull(scope, from: member))
                        }
                    }
                }
                // The timer runs once there is a large circle to reconcile, until events stop.
                guard !state.reconcileTimerRunning else { return pulls }
                state.reconcileTimerRunning = true
                let timer: Effect<Action> = .run { [clock, limits] send in
                    while (try? await clock.sleep(for: limits.reconcileInterval)) != nil {
                        await send(.reconcile)
                    }
                }
                .cancellable(id: CancelID.reconcileTimer, cancelInFlight: true)
                return .merge(pulls, timer)

            case .incomingEnded:
                state.reconcileTimerRunning = false
                return .cancel(id: CancelID.reconcileTimer)

            case let .reconcilePull(scope, server):
                let since = haveSince()
                let digests = Self.isOpen(scope, book: state.book)
                return .run { [mesh, recordStore, limits] send in
                    let request = await Self.pullRequest(scope: scope, since: since, digests: digests,
                                                         limits: limits, store: recordStore)
                    if let reply = try? await mesh.pull(request, server) {
                        await send(.pulled(reply, scope: scope, from: server))
                    }
                }

            case let .pageMembers(id, server):
                guard state.book.circles[id]?.kind == .open, state.paging.insert(id).inserted else { return .none }
                state.pagingUnfinished.insert(id)
                let candidates = server.map { [$0] } ?? Self.servers(of: .circle(id), state: state)
                let book = state.book
                let receivedAt = Self.millis(now)
                return .run { [mesh, paging, recordStore] send in
                    let saved = try? await paging.cursor(id)
                    if saved?.done == true {
                        await send(.pagingStopped(id, done: true))
                        return
                    }
                    if saved == nil { try? await paging.save(id, nil, false) }
                    var source: IdentityHash?
                    if let server {
                        source = server
                    } else {
                        for candidate in candidates where await mesh.hasPath(candidate) {
                            source = candidate
                            break
                        }
                    }
                    var after = saved?.after
                    var finished = false
                    while let from = source {
                        let request = SyncRequest(scope: .circle(id), have: [], since: 0,
                                                  membersAfter: after, membersPage: true)
                        guard let reply = try? await mesh.pull(request, from) else { break }
                        // The page's joins are verified, authorized and stored here, BEFORE the
                        // cursor moves past them, then applied to the book.
                        var stored: [RecordEnvelope] = []
                        for bytes in reply.records {
                            guard let record = RecordEnvelope(verifying: bytes), record.scope == .circle(id),
                                  record.kind == .join, Authorization.mayWrite(record, book: book)
                            else { continue }
                            if (try? await recordStore.append(record, receivedAt)) == true { stored.append(record) }
                        }
                        if !stored.isEmpty {
                            await send(.membershipLoaded(id, stored))
                            await send(.delegate(.stored(stored)))
                        }
                        let done = reply.nextMember == nil
                        if let next = reply.nextMember { after = next }
                        // Saved after each page, so a relaunch resumes here.
                        try? await paging.save(id, after, done)
                        if done {
                            finished = true
                            break
                        }
                    }
                    await send(.pagingStopped(id, done: finished))
                }

            case let .pagingStopped(id, done):
                state.paging.remove(id)
                if done { state.pagingUnfinished.remove(id) }
                return .none

            case let .friendsChanged(friends):
                state.friends = friends
                return .none

            case let .joinStarted(id):
                if !state.book.isParticipant(state.me, in: id) { state.joining.insert(id) }
                return .none

            case .delegate:
                return .none
            }
        }
    }

    // MARK: - Outbox

    /// When there are rows owed (to `peer`, or to anyone when nil), retry them after
    /// `Outbox.reachableSettleDelay`: what just became reachable gets time to prove what the mesh
    /// held for it, and to pull from me (its `have` list settles rows), before a second copy goes.
    private func scheduleOutboxRetry(peer: IdentityHash?, flushed: [OutboxKey]) -> Effect<Action> {
        .run { [outbox, clock] send in
            guard let rows = try? await outbox.rows(),
                  rows.contains(where: { peer == nil || $0.recipient == peer })
            else { return }
            try await clock.sleep(for: Outbox.reachableSettleDelay)
            await send(.outboxRetry(peer, flushed: flushed))
        }
    }

    /// One pass over the outbox (at launch, on `transportOnline`, on `peerReachable(peer)`):
    /// expired rows end; `flushed` rows (the mesh just sent what it held for `peer`) count as a try;
    /// every other owed row whose recipient has a path, that has tries left and is past
    /// `Outbox.minRetryGap` (ignored at launch), is rebuilt from the stored record and sent; a
    /// recipient with no path has its path requested (no try is counted).
    private func outboxPass(_ state: State, launch: Bool, peer: IdentityHash? = nil,
                            flushed: [OutboxKey] = []) -> Effect<Action> {
        let settled = state.outboxSettled
        let nowMs = Self.millis(now)
        return .run { [mesh, outbox, recordStore] _ in
            try? await outbox.expire(nowMs > Outbox.expiry ? nowMs - Outbox.expiry : 0)
            guard var rows = try? await outbox.rows(), !rows.isEmpty else { return }
            if let peer { rows = rows.filter { $0.recipient == peer } }
            rows = rows.filter {
                !settled.contains(OutboxKey(record: $0.record, recipient: $0.recipient))
                    && $0.attempts < Outbox.maxAttempts
            }
            let flushedSet = Set(flushed)
            for key in flushed where rows.contains(where: { $0.record == key.record && $0.recipient == key.recipient }) {
                try? await outbox.markTried(key.record, [key.recipient], nowMs)
            }
            rows.removeAll { flushedSet.contains(OutboxKey(record: $0.record, recipient: $0.recipient)) }

            var hasPath: [IdentityHash: Bool] = [:]
            for row in rows where hasPath[row.recipient] == nil {
                hasPath[row.recipient] = await mesh.hasPath(row.recipient)
            }
            for (recipient, reachable) in hasPath.sorted(by: { $0.key < $1.key }) where !reachable {
                await mesh.requestPath(recipient)
            }
            let due = rows.filter {
                hasPath[$0.recipient] == true
                    && (launch || $0.lastTriedAt == 0 || nowMs >= $0.lastTriedAt + Outbox.minRetryGap)
            }
            var order: [RecordID] = []
            var byRecord: [RecordID: [IdentityHash]] = [:]
            for row in due {
                if byRecord[row.record] == nil { order.append(row.record) }
                byRecord[row.record, default: []].append(row.recipient)
            }
            for id in order {
                guard let recipients = byRecord[id] else { continue }
                let found: RecordEnvelope?
                do { found = try await recordStore.record(id) } catch { continue }
                guard let record = found else {
                    // The record is gone from my store: nothing to send, ever.
                    for recipient in recipients { try? await outbox.settle([id], recipient) }
                    continue
                }
                try? await outbox.markTried(id, recipients, nowMs)
                await mesh.deliver(record, recipients)
            }
        }
    }

    // MARK: - Receiving

    /// Authorizes `records` against the book, applies rosters, then `join`, `leave` and `ban`,
    /// holds what waits for a roster or (open circle) for its author's `join`, files held records a
    /// change admits, and stores the rest. `sender`: the peer they came from, when known; it is
    /// asked for a missing `join` and is never a forward target. `thumbs`: the blobs that came in
    /// the same reply; they are reported once these records are stored.
    private func accept(_ records: [RecordEnvelope], from sender: IdentityHash?, thumbs: [Data] = [],
                        _ state: inout State) -> Effect<Action> {
        var toStore: [RecordEnvelope] = []
        var changed: Set<CircleID> = []
        var membership: Set<CircleID> = []
        var joined: [(CircleID, IdentityHash)] = []
        var asks: [(CircleID, IdentityHash)] = []
        let ordered = records.sorted { ($0.issuedAt, $0.id) < ($1.issuedAt, $1.id) }
        for record in ordered where record.kind == .roster {
            guard Authorization.mayWrite(record, book: state.book),
                  let roster = record.decode(RosterBody.self) else { continue }
            toStore.append(record)
            let id = roster.body.circle
            let wasMember = state.book.isParticipant(state.me, in: id)
            if state.book.apply(roster) {
                changed.insert(id)
                if state.book.circles[id]?.kind == .open { membership.insert(id) }
                if !wasMember, state.book.isParticipant(state.me, in: id), record.author != state.me {
                    joined.append((id, record.author))
                }
            }
        }
        // Membership is decided first, so a post and its author's `join` arriving together are
        // both accepted; what is stored keeps the issue order.
        let rest = ordered.filter { Self.membershipKinds.contains($0.kind) }
            + ordered.filter { $0.kind != .roster && !Self.membershipKinds.contains($0.kind) }
        var accepted: Set<RecordID> = []
        for record in rest {
            if Authorization.mayWrite(record, book: state.book) {
                accepted.insert(record.id)
                if case let .circle(id) = record.scope, state.book.applyMembership(record) {
                    changed.insert(id)
                    membership.insert(id)
                }
            } else if case let .circle(id) = record.scope, state.book.circles[id] == nil {
                hold(record, &state)
            } else if let id = Self.waitsForJoin(record, book: state.book) {
                hold(record, &state)
                asks.append((id, record.author))
            }
        }
        toStore += ordered.filter { accepted.contains($0.id) }
        clearJoining(&state)
        let filed = fileHeld(&state, circles: changed)
        // Joining a circle: fetch what it already holds from the owner who added me.
        let backfill: [Effect<Action>] = joined.map { .send(.pullScope(.circle($0.0), from: $0.1)) }
        let notices: [Effect<Action>] = membership.sorted().map { .send(.delegate(.membershipChanged($0))) }
        return .merge([store(toStore, state, from: sender, thumbs: thumbs), store(filed, state),
                       askMembers(asks, from: sender, &state)]
                      + backfill + notices)
    }

    private func hold(_ record: RecordEnvelope, _ state: inout State) {
        guard !state.held.contains(where: { $0.id == record.id }) else { return }
        state.held.append(record)
        if state.held.count > Self.maxHeld {
            state.held.removeFirst(state.held.count - Self.maxHeld)
        }
    }

    /// Takes out of `held` and returns the records of `circles` that are now writable; drops those
    /// whose circle is now known but refuses them, except an open circle's record still waiting for
    /// its author's `join`.
    private func fileHeld(_ state: inout State, circles: Set<CircleID>) -> [RecordEnvelope] {
        guard !circles.isEmpty, !state.held.isEmpty else { return [] }
        var filed: [RecordEnvelope] = []
        // Held `join`, `leave` and `ban` records first, applied to the book as they are filed (in
        // issue order): one that waited for its circle's roster (or for the launch's load) must
        // count here as it does wherever else it is stored, and may admit its author's held posts.
        let membership = state.held
            .filter { record in
                guard Self.membershipKinds.contains(record.kind), case let .circle(id) = record.scope else { return false }
                return circles.contains(id) && state.book.circles[id] != nil
            }
            .sorted { ($0.issuedAt, $0.id) < ($1.issuedAt, $1.id) }
        for record in membership where Authorization.mayWrite(record, book: state.book) {
            state.book.applyMembership(record)
            filed.append(record)
            state.held.removeAll { $0.id == record.id }
        }
        let book = state.book
        state.held.removeAll { record in
            guard case let .circle(id) = record.scope, circles.contains(id), book.circles[id] != nil
            else { return false }
            if Authorization.mayWrite(record, book: book) {
                filed.append(record)
                return true
            }
            return Self.waitsForJoin(record, book: book) == nil
        }
        return filed
    }

    /// The open circle `record` waits in: a record other than a roster or membership change, by an
    /// author who is not a participant there and not banned. Nil for anything else.
    static func waitsForJoin(_ record: RecordEnvelope, book: CircleBook) -> CircleID? {
        guard case let .circle(id) = record.scope, let circle = book.circles[id], circle.kind == .open,
              !circle.dissolved, record.kind != .roster, !membershipKinds.contains(record.kind),
              !book.isParticipant(record.author, in: id), !book.isBanned(record.author, in: id)
        else { return nil }
        return id
    }

    /// Asks `sender` (else the author) for the membership records of each held record's author,
    /// once per (circle, author) until answered.
    private func askMembers(_ asks: [(CircleID, IdentityHash)], from sender: IdentityHash?,
                            _ state: inout State) -> Effect<Action> {
        var byServer: [IdentityHash: [CircleID: [IdentityHash]]] = [:]
        for (circle, author) in asks where state.membersAsked.insert(ForwardKey(circle: circle, author: author)).inserted {
            byServer[sender ?? author, default: [:]][circle, default: []].append(author)
        }
        guard !byServer.isEmpty else { return .none }
        let plan = byServer
        return .run { [mesh] send in
            for (server, circles) in plan.sorted(by: { $0.key < $1.key }) {
                for (circle, people) in circles.sorted(by: { $0.key < $1.key }) {
                    let request = SyncRequest(scope: .circle(circle), have: [], since: 0, membersOf: people)
                    var reply = try? await mesh.pull(request, server)
                    var answeredBy: IdentityHash? = reply == nil ? nil : server
                    // The sender did not answer: the authors serve their own records.
                    if reply == nil {
                        for author in people where author != server {
                            guard await mesh.hasPath(author) else { continue }
                            if let answer = try? await mesh.pull(request, author) {
                                reply = answer
                                answeredBy = author
                                break
                            }
                        }
                    }
                    await send(.membersPulled(reply, circle: circle, people: people, from: answeredBy))
                }
            }
        }
    }

    private func clearJoining(_ state: inout State) {
        let book = state.book
        let me = state.me
        state.joining = state.joining.filter { !book.isParticipant(me, in: $0) }
    }

    /// Reads the stored rosters and memberships into a book.
    private func loadBook() -> Effect<Action> {
        .run { [recordStore] send in
            let rosters = try await recordStore.all([.roster]).compactMap { $0.decode(RosterBody.self) }
            let membership = try await recordStore.all(Array(Self.membershipKinds))
            await send(.bookLoaded(CircleBook.rebuild(from: rosters, membership: membership)))
        } catch: { _, send in
            await send(.bookLoadFailed)
        }
    }

    /// Tells the person, once, when no more failures have come for `unsavedNoticeDelay`.
    private func noticeUnsaved() -> Effect<Action> {
        .run { [clock] send in
            try await clock.sleep(for: Self.unsavedNoticeDelay)
            await send(.unsavedNoticeDue)
        }
        .cancellable(id: CancelID.unsavedNotice, cancelInFlight: true)
    }

    /// Stores a record of mine, then sends it to the people `before` (the book without it) names. A
    /// record the store could not take is not sent: this phone could not serve it, nor take it back.
    private func saveAndSend(_ record: RecordEnvelope, before: CircleBook, _ state: State) -> Effect<Action> {
        let (me, friends, limits) = (state.me, state.friends, limits)
        let wantsInterest = Self.isLargeOpen(record.scope, book: before, limits: limits)
        let createdAt = Self.millis(now)
        return .run { [mesh, outbox, recordStore] send in
            do {
                if try await recordStore.append(record, createdAt) {
                    await send(.delegate(.stored([record])))
                    if Self.hasPhotos(record) { await send(.delegate(.postStored(record.id, from: nil))) }
                }
            } catch {
                await send(.publishFailed(Unsaved(record: record, before: before)))
                return
            }
            let interested = wantsInterest ? await Interest.of(record, friends: friends, store: recordStore) : []
            let recipients = Recipients.of(record, me: me, book: before, friends: friends,
                                           interested: interested, limits: limits)
            // Owed rows are written BEFORE the send: a crash between the two loses nothing.
            if !recipients.isEmpty { try? await outbox.enqueue(record.id, recipients, createdAt) }
            var pathless: [IdentityHash] = []
            for recipient in recipients where !(await mesh.hasPath(recipient)) {
                pathless.append(recipient)
            }
            await mesh.deliver(record, recipients)
            let onAir = recipients.filter { !pathless.contains($0) }
            if !onAir.isEmpty { try? await outbox.markTried(record.id, onAir, createdAt) }
            if !pathless.isEmpty {
                await send(.outboxQueued(pathless.map { OutboxKey(record: record.id, recipient: $0) }))
            }
        }
    }

    /// Appends to the store and reports what was new. Of what was new, the records `state` says to
    /// forward (`isForwardable`) are passed on as `.forward`, so a record arriving from several
    /// peers is forwarded once: only the insertion that stored it forwards.
    ///
    /// Photos: `thumbs` (the blobs of the reply these records came in) are reported as
    /// `thumbsArrived` once the records are in the store, where their posts can be looked up; then
    /// each newly stored post with photos is reported as `postStored`, so whoever fetches its
    /// thumbnails first sees the ones that came along. Such a post that I forward and that came
    /// straight from its author (`sender` is the author) is then reported as `photoPostSeeded`.
    private func store(_ records: [RecordEnvelope], _ state: State, from sender: IdentityHash? = nil,
                       thumbs: [Data] = []) -> Effect<Action> {
        guard !records.isEmpty || !thumbs.isEmpty else { return .none }
        let receivedAt = Self.millis(now)
        let forwardable = Set(records.filter { isForwardable($0, state, now: receivedAt) }.map(\.id))
        return .run { [recordStore] send in
            var stored: [RecordEnvelope] = []
            for record in records where (try? await recordStore.append(record, receivedAt)) == true {
                stored.append(record)
            }
            if !stored.isEmpty { await send(.delegate(.stored(stored))) }
            if !thumbs.isEmpty { await send(.delegate(.thumbsArrived(thumbs))) }
            for record in stored where Self.hasPhotos(record) {
                await send(.delegate(.postStored(record.id, from: sender)))
                if forwardable.contains(record.id), sender == record.author {
                    await send(.delegate(.photoPostSeeded(record.id)))
                }
            }
            let onward = stored.filter { forwardable.contains($0.id) }
            if !onward.isEmpty { await send(.forward(onward, from: sender)) }
        }
    }

    /// Whether `record` is a post that names at least one photo.
    static func hasPhotos(_ record: RecordEnvelope) -> Bool {
        guard record.kind == .post, let body = record.decode(PostBody.self)?.body else { return false }
        return !body.media.isEmpty
    }

    // MARK: - Forwarding

    /// Whether I pass `record` on when it is new to me: it is in an open circle above
    /// `largeAbove` participants, I take part and did not write it, it is not a `join` or `leave`,
    /// and it was issued within `forwardMaxAgeMilliseconds`.
    private func isForwardable(_ record: RecordEnvelope, _ state: State, now nowMs: UInt64) -> Bool {
        guard record.author != state.me, Spread.classify(record.kind) != .membership,
              Self.isLargeOpen(record.scope, book: state.book, limits: limits),
              case let .circle(id) = record.scope, state.book.isParticipant(state.me, in: id)
        else { return false }
        return record.issuedAt <= nowMs ? nowMs - record.issuedAt <= limits.forwardMaxAgeMilliseconds : true
    }

    /// Delivers each record to `Spread.forwardTargets` (never its author or `sender`), at most
    /// `forwardsPerAuthorPerHour` records per author per circle. No outbox rows: best effort.
    private func forward(_ records: [RecordEnvelope], from sender: IdentityHash?, _ state: inout State) -> Effect<Action> {
        let nowMs = Self.millis(now)
        let cutoff = nowMs > Self.forwardWindowMilliseconds ? nowMs - Self.forwardWindowMilliseconds : 0
        for (key, times) in state.forwardLog {
            let recent = times.filter { $0 >= cutoff }
            state.forwardLog[key] = recent.isEmpty ? nil : recent
        }
        var sends: [(RecordEnvelope, [IdentityHash])] = []
        for record in records {
            guard case let .circle(id) = record.scope else { continue }
            let key = ForwardKey(circle: id, author: record.author)
            guard (state.forwardLog[key]?.count ?? 0) < limits.forwardsPerAuthorPerHour else { continue }
            var excluding: Set<IdentityHash> = [record.author]
            if let sender { excluding.insert(sender) }
            let targets = Spread.forwardTargets(record: record.id, kind: record.kind,
                                                participants: state.book.participants(of: id),
                                                me: state.me, excluding: excluding, limits: limits)
            guard !targets.isEmpty else { continue }
            state.forwardLog[key, default: []].append(nowMs)
            sends.append((record, targets))
        }
        guard !sends.isEmpty else { return .none }
        let deliveries = sends
        return .run { [mesh] _ in
            for (record, targets) in deliveries { await mesh.deliver(record, targets) }
        }
    }

    /// Reads an open circle's `join`, `leave` and `ban` records from the store into the book.
    private func loadMembership(_ id: CircleID) -> Effect<Action> {
        .run { [recordStore] send in
            let records = (try? await recordStore.records(.circle(id))) ?? []
            await send(.membershipLoaded(id, records.filter { Self.membershipKinds.contains($0.kind) }))
        }
    }

    // MARK: - Catch-up

    /// The start of the have-set window.
    private func haveSince() -> UInt64 {
        let nowMs = Self.millis(now)
        return nowMs > Self.haveWindowMilliseconds ? nowMs - Self.haveWindowMilliseconds : 0
    }

    /// The pull for `scope`: today's form (`have` lists my ids issued at or after `since`) unless
    /// `digests` (an open circle) and I hold more than `digestAbove` ids in the window; then `have`
    /// is empty and `digest` (per day) and `governance` (every `roster` and `ban`, any age) are set.
    /// In an open circle's `have` form, `have` also lists my older rosters and bans, since the
    /// responder serves those whatever their age.
    ///
    /// Every form sets `thumbs`: the responder sends the thumbnails it holds for the posts it
    /// returns (a digest answer returns no posts; the `want` requests that follow it ask again).
    static func pullRequest(scope: SocialKernel.Scope, since: UInt64, digests: Bool, limits: SpreadLimits,
                            store: RecordStore) async -> SyncRequest {
        guard digests else {
            let have = (try? await store.recordIDs(scope, since)) ?? []
            return SyncRequest(scope: scope, have: have, since: since, thumbs: true)
        }
        let all = (try? await store.stamps(scope, 0)) ?? []
        let window = all.filter { $0.issuedAt >= since }
        let governance = all.filter { $0.kind == .roster || $0.kind == .ban }
        guard window.count > limits.digestAbove else {
            let older = governance.filter { $0.issuedAt < since }
            return SyncRequest(scope: scope, have: (older + window).map(\.id), since: since, thumbs: true)
        }
        return SyncRequest(scope: scope, have: [], since: since, digest: ScopeDigest.days(window),
                           governance: ScopeDigest.governance(governance.map(\.id)), thumbs: true)
    }

    /// Asks `server` for the ids in `differing` that I lack, at most `maxWant` per request; what
    /// comes back is accepted as any pull.
    private func fetchDiffering(_ differing: [DayIDs], scope: SocialKernel.Scope, from server: IdentityHash) -> Effect<Action> {
        .run { [mesh, recordStore] send in
            let firstDay = UInt64(differing.map(\.day).min() ?? 0)
            let held = Set(((try? await recordStore.stamps(scope, firstDay * ScopeDigest.millisecondsPerDay)) ?? []).map(\.id))
            var seen: Set<RecordID> = []
            var lacking: [RecordID] = []
            for id in differing.flatMap(\.ids) where !held.contains(id) && seen.insert(id).inserted {
                lacking.append(id)
            }
            for start in stride(from: 0, to: lacking.count, by: Self.maxWant) {
                let batch = Array(lacking[start..<min(start + Self.maxWant, lacking.count)])
                let request = SyncRequest(scope: scope, have: [], since: 0, want: batch, thumbs: true)
                guard let answer = try? await mesh.pull(request, server) else { return }
                await send(.pulled(SyncReply(records: answer.records, blobs: answer.blobs), scope: scope, from: server))
            }
        }
    }

    /// `members` in ascending `SHA256(me ‖ interval ‖ member)` (`interval` as 8 big-endian bytes):
    /// a different order each interval, and a different one on each phone.
    static func reconcileOrder(_ members: Set<IdentityHash>, me: IdentityHash, interval: UInt64) -> [IdentityHash] {
        var prefix = me.bytes
        prefix.append(contentsOf: (0..<8).map { UInt8(truncatingIfNeeded: interval >> (8 * (7 - $0))) })
        return members
            .map { member -> (Data, IdentityHash) in
                var message = prefix
                message.append(member.bytes)
                return (Data(SHA256.hash(data: message)), member)
            }
            .sorted { $0.0.lexicographicallyPrecedes($1.0) }
            .map(\.1)
    }

    /// Whether `scope` is an `open` circle in `book`.
    static func isOpen(_ scope: SocialKernel.Scope, book: CircleBook) -> Bool {
        guard case let .circle(id) = scope else { return false }
        return book.circles[id]?.kind == .open
    }

    /// Whether `scope` is an open circle above `limits.largeAbove` participants in `book`.
    static func isLargeOpen(_ scope: SocialKernel.Scope, book: CircleBook, limits: SpreadLimits) -> Bool {
        guard case let .circle(id) = scope, book.circles[id]?.kind == .open else { return false }
        return Spread.isLarge(book.participants(of: id).count, limits: limits)
    }

    // MARK: - Serving

    /// The serve responder: the records in the requested scope that the requester lacks, issued at or
    /// after `since`, if `Authorization.mayRead` allows the requester; else an empty reply. The book
    /// is rebuilt from the rosters in the store, so it is never older than what this node holds.
    ///
    /// An identified requester settles my outbox rows for every record it names in `have` and every
    /// record the reply serves it: either way it has them.
    ///
    /// Photos: a request with `thumbs` gets, after the records and within the cap, the `thumb`
    /// (the tier named `thumb`) of each post in the reply that `blobs` holds (`withThumbs`). No
    /// `blobs` store, or a request without `thumbs` (an older peer), gets records only.
    static func respond(to request: SyncRequest, requester: IdentityHash?, store: RecordStore,
                        outbox: OutboxStore = .disabled, limits: SpreadLimits = .standard,
                        blobs: BlobStore? = nil, blocked: Set<IdentityHash> = [],
                        thumb: String = MediaLimits.standard.thumb.name,
                        maxBytes: Int = maxSyncResponseBytes) async -> SyncReply {
        var reply = await reply(to: request, requester: requester, store: store, limits: limits)
        if let requester {
            let served = reply.records.compactMap { RecordEnvelope(storedBytes: $0)?.id }
            let held = request.have + served
            if !held.isEmpty { try? await outbox.settle(held, requester) }
        }
        if request.thumbs == true, let blobs {
            reply = await withThumbs(reply, scope: request.scope, store: store, blobs: blobs, blocked: blocked,
                                     thumb: thumb, maxBytes: maxBytes)
        }
        return reply
    }

    /// `reply` with the thumbnails this phone holds for its posts, in the posts' order, as many as
    /// keep the encoding under `maxBytes` (`capSyncReply`: no record is ever left out for one). The
    /// records are the ones the requester was already allowed. A post gets no thumbnail when its
    /// author is in `blocked`, or when its author retracted it in this scope; a thumbnail this phone
    /// does not hold is simply absent, and the requester fetches it on its own.
    static func withThumbs(_ reply: SyncReply, scope: SocialKernel.Scope, store: RecordStore, blobs: BlobStore,
                           blocked: Set<IdentityHash>, thumb: String, maxBytes: Int) async -> SyncReply {
        let posts = reply.records
            .compactMap(RecordEnvelope.init(storedBytes:))
            .filter { $0.kind == .post && !blocked.contains($0.author) && hasPhotos($0) }
        guard !posts.isEmpty else { return reply }
        let retracted = retractedPosts(in: (try? await store.records(scope)) ?? [])
        var seen: Set<BlobID> = []
        var bytes: [Data] = []
        for post in posts where !retracted.contains(post.id) {
            for item in post.decode(PostBody.self)?.body.media ?? [] {
                guard let tier = item.tier(thumb), seen.insert(tier.hash).inserted,
                      let data = await blobs.data(tier.hash) else { continue }
                bytes.append(data)
            }
        }
        guard !bytes.isEmpty else { return reply }
        var out = reply
        out.blobs = bytes
        return capSyncReply(out, maxBytes: maxBytes)
    }

    /// The ids of the posts in `records` (one scope) that their own author retracted there: the
    /// feed fold's rule.
    static func retractedPosts(in records: [RecordEnvelope]) -> Set<RecordID> {
        var byID: [RecordID: RecordEnvelope] = [:]
        for record in records where record.kind == .post { byID[record.id] = record }
        var out: Set<RecordID> = []
        for record in records where record.kind == .retract {
            guard let target = record.decode(RetractBody.self)?.body.target, let post = byID[target],
                  post.author == record.author, post.scope == record.scope else { continue }
            out.insert(target)
        }
        return out
    }

    /// In an `open` circle, records by an author banned there are never served, other than their
    /// `leave`. The book for that is built from the scope's rosters and bans only (not its joins).
    ///
    /// The special forms, each only for a requester `mayRead` allows: `membersOf` (each named
    /// person's membership records), `want` (exactly those records), `membersPage` (a page of
    /// current participants' joins) and `digest` (the differing days' ids, plus every `roster` and
    /// `ban` when `governance` differs).
    private static func reply(to request: SyncRequest, requester: IdentityHash?, store: RecordStore,
                              limits: SpreadLimits) async -> SyncReply {
        guard let records = try? await store.records(request.scope) else { return .empty }
        var book = CircleBook()
        var rosters: [SignedRecord<RosterBody>] = []
        if case .circle = request.scope {
            rosters = records.filter { $0.kind == .roster }.compactMap { $0.decode(RosterBody.self) }
            book = CircleBook.rebuild(from: rosters, membership: records.filter { $0.kind == .ban })
        }
        let have = Set(request.have)
        guard Authorization.mayRead(request.scope, reader: requester, book: book) else {
            // Someone the newest roster dropped gets that roster, so they learn of it.
            guard case let .circle(id) = request.scope, let owner = book.circles[id]?.owner else { return .empty }
            let former = Set(rosters.filter { $0.author == owner }.flatMap(\.body.members))
            let removal = records.filter {
                !have.contains($0.id)
                    && Authorization.mayReadRemoval($0, reader: requester, book: book, formerMembers: former)
            }
            return capSyncReply(SyncReply(records: removal.map(\.bytes)))
        }
        var servable = records
        if case let .circle(id) = request.scope, book.circles[id]?.kind == .open {
            servable = records.filter { $0.kind == .leave || !book.isBanned($0.author, in: id) }
        }
        if let people = request.membersOf {
            return capSyncReply(SyncReply(records: membershipRecords(of: people, in: servable).map(\.bytes)))
        }
        if let want = request.want {
            let wanted = Set(want)
            return capSyncReply(SyncReply(records: servable.filter { wanted.contains($0.id) }.map(\.bytes)))
        }
        if request.membersPage == true, case let .circle(id) = request.scope, book.circles[id]?.kind == .open {
            return memberPage(after: request.membersAfter, of: id, records: records, book: book, size: limits.memberPage)
        }
        if let digest = request.digest {
            return digestReply(digest, governance: request.governance, since: request.since,
                               records: records, servable: servable)
        }
        // An open circle's charter and bans count whatever their age: someone joining an old
        // group needs them (the requester lists the ones it holds in `have`).
        let open = isOpen(request.scope, book: book)
        let missing = servable.filter {
            ($0.issuedAt >= request.since || (open && ($0.kind == .roster || $0.kind == .ban)))
                && !have.contains($0.id)
        }
        return capSyncReply(SyncReply(records: missing.map(\.bytes)))
    }

    /// For each of my days (records issued at or after `since`) whose digest differs from the
    /// request's, or that the request lacks, that day's ids; and every `roster` and `ban` of any
    /// age when the governance digest differs.
    static func digestReply(_ digest: [DayDigest], governance: Data?, since: UInt64,
                            records: [RecordEnvelope], servable: [RecordEnvelope]) -> SyncReply {
        let window = servable.filter { $0.issuedAt >= since }
        let theirs = Dictionary(digest.map { ($0.day, $0.xor) }, uniquingKeysWith: { first, _ in first })
        let mine = ScopeDigest.days(window.map { RecordStamp(id: $0.id, issuedAt: $0.issuedAt, kind: $0.kind) })
        let differingDays = Set(mine.filter { theirs[$0.day] != $0.xor }.map(\.day))
        var byDay: [UInt32: [RecordID]] = [:]
        for record in window {
            let day = ScopeDigest.day(of: record.issuedAt)
            if differingDays.contains(day) { byDay[day, default: []].append(record.id) }
        }
        let differing = byDay.keys.sorted().map { DayIDs(day: $0, ids: byDay[$0] ?? []) }
        let governing = records.filter { $0.kind == .roster || $0.kind == .ban }
        let sameGovernance = governance == ScopeDigest.governance(governing.map(\.id))
        let served = sameGovernance ? [] : servable.filter { $0.kind == .roster || $0.kind == .ban }
        return capKeepingFields(SyncReply(records: served.map(\.bytes), differing: differing))
    }

    /// Up to `size` current participants' newest `join` records, in ascending author order after
    /// `after`, with `nextMember` set when more remain. Participants are worked out from the
    /// stored records' newest own `join` or `leave` (verified when they were stored) and the bans
    /// in `book`, without re-verifying every join.
    static func memberPage(after: IdentityHash?, of id: CircleID, records: [RecordEnvelope], book: CircleBook,
                           size: Int) -> SyncReply {
        var newest: [IdentityHash: RecordEnvelope] = [:]
        for record in records where record.kind == .join || record.kind == .leave {
            if let current = newest[record.author], (current.issuedAt, current.id) > (record.issuedAt, record.id) { continue }
            newest[record.author] = record
        }
        let members = newest
            .filter { $0.value.kind == .join && !book.isBanned($0.key, in: id) }
            .keys
            .filter { after == nil || $0 > after! }
            .sorted()
        let page = Array(members.prefix(max(size, 1)))
        let next = members.count > page.count ? page.last : nil
        return capKeepingFields(SyncReply(records: page.compactMap { newest[$0]?.bytes }, nextMember: next), paged: true)
    }

    /// `capSyncReply` for a reply with `differing` or `nextMember`: the records are cut to fit
    /// with those fields included (so the transport's own cap leaves the reply as it is), and a
    /// `differing` list too long alone is cut by whole days from the end. A member page (`paged`)
    /// cut short ends at the last join that fit, with `nextMember` pointing there, so the next
    /// page resumes from it.
    static func capKeepingFields(_ reply: SyncReply, paged: Bool = false,
                                 maxBytes: Int = maxSyncResponseBytes) -> SyncReply {
        func fits(_ candidate: SyncReply) -> Bool { encodeSyncReply(candidate).count < maxBytes }
        if fits(reply) { return reply }
        var trimmed = reply
        trimmed.records = []
        while !fits(trimmed), var days = trimmed.differing, !days.isEmpty {
            days.removeLast()
            trimmed.differing = days
        }
        var fitting = 0
        var tooBig = reply.records.count + 1
        while tooBig - fitting > 1 {
            let mid = (fitting + tooBig) / 2
            var candidate = trimmed
            candidate.records = Array(reply.records.prefix(mid))
            if paged, mid > 0, let last = RecordEnvelope(storedBytes: reply.records[mid - 1]) {
                candidate.nextMember = last.author
            }
            if fits(candidate) { fitting = mid } else { tooBig = mid }
        }
        trimmed.records = Array(reply.records.prefix(fitting))
        if paged, fitting < reply.records.count, fitting > 0,
           let last = RecordEnvelope(storedBytes: reply.records[fitting - 1]) {
            trimmed.nextMember = last.author
        }
        return trimmed
    }

    /// Each person's newest own `join`, newest own `leave`, and the newest `ban` naming them, of
    /// `records` (one scope, `issuedAt` ascending).
    static func membershipRecords(of people: [IdentityHash], in records: [RecordEnvelope]) -> [RecordEnvelope] {
        let wanted = Set(people)
        var newest: [String: RecordEnvelope] = [:]
        func keep(_ key: String, _ record: RecordEnvelope) {
            if let current = newest[key], (current.issuedAt, current.id) > (record.issuedAt, record.id) { return }
            newest[key] = record
        }
        for record in records {
            switch record.kind {
            case .join, .leave:
                if wanted.contains(record.author) { keep("\(record.kind.rawValue) \(record.author.hex)", record) }
            case .ban:
                if let target = record.decode(BanBody.self)?.body.member, wanted.contains(target) {
                    keep("ban \(target.hex)", record)
                }
            default:
                break
            }
        }
        return newest.values.sorted { ($0.issuedAt, $0.id) < ($1.issuedAt, $1.id) }
    }

    // MARK: - Scopes

    /// Whether a nudge from `sender` about `scope` could name a record I may receive. A circle I do
    /// not know yet is plausible: the nudge may name the roster that adds me. So is a roster from
    /// the owner of a circle that dropped me: it may add me again. A known open circle: when I take
    /// part in it or am joining it (`joining`); anyone may write there. A public log: from its owner,
    /// or about an answer from anyone when the log is mine or a friend's.
    static func nudgeIsPlausible(scope: SocialKernel.Scope, kind: RecordKind, sender: IdentityHash, me: IdentityHash,
                                 book: CircleBook, joining: Set<CircleID> = []) -> Bool {
        switch scope {
        case let .publicLog(author):
            if sender == author { return true }
            return Authorization.memberAnswerKinds.contains(kind)
                && (author == me || book.participants(of: FriendsCircle.id(of: author)).contains(me))
        case .direct:
            return Authorization.mayRead(scope, reader: me, book: book)
                && Authorization.mayRead(scope, reader: sender, book: book)
        case let .circle(id):
            guard let circle = book.circles[id] else { return true }
            if kind == .roster, sender == circle.owner, !circle.dissolved { return true }
            if circle.kind == .open {
                return !circle.dissolved && (book.isParticipant(me, in: id) || joining.contains(id))
            }
            return Authorization.mayRead(scope, reader: me, book: book)
                && Authorization.mayRead(scope, reader: sender, book: book)
        }
    }

    /// Every scope I can read: my circles, and the direct and public logs of my friends.
    static func readableScopes(_ state: State) -> [SocialKernel.Scope] {
        var scopes: [SocialKernel.Scope] = state.book.circles(containing: state.me).map { .circle($0.id) }
        for friend in state.friends.sorted() {
            scopes.append(.direct(state.me, friend))
            scopes.append(.publicLog(friend))
        }
        return scopes
    }

    /// The scopes I share with `peer`: circles we both take part in, except large open circles (the
    /// reconcile timer covers those), and, for a friend, our direct log and their public log.
    static func sharedScopes(with peer: IdentityHash, state: State,
                             limits: SpreadLimits = .standard) -> [SocialKernel.Scope] {
        var scopes: [SocialKernel.Scope] = state.book.circles(containing: state.me)
            .filter { state.book.isParticipant(peer, in: $0.id) }
            .filter { !isLargeOpen(.circle($0.id), book: state.book, limits: limits) }
            .map { .circle($0.id) }
        if state.friends.contains(peer) {
            scopes.append(.direct(state.me, peer))
            scopes.append(.publicLog(peer))
        }
        return scopes
    }

    /// Who may serve `scope` to me: its participants other than me (circle), the other party
    /// (direct), the author then my friends (public log). Never me.
    static func servers(of scope: SocialKernel.Scope, state: State) -> [IdentityHash] {
        switch scope {
        case let .circle(id):
            return state.book.participants(of: id).subtracting([state.me]).sorted()
        case .direct:
            guard let parties = scope.parties else { return [] }
            return [parties.low, parties.high].filter { $0 != state.me }
        case let .publicLog(author):
            return [author].filter { $0 != state.me } + state.friends.subtracting([author, state.me]).sorted()
        }
    }

    static func millis(_ date: Date) -> UInt64 {
        UInt64(max(0, date.timeIntervalSince1970 * 1000))
    }

    static func millis(_ duration: Duration) -> UInt64 {
        let (seconds, attoseconds) = duration.components
        return UInt64(max(0, seconds)) * 1000 + UInt64(max(0, attoseconds) / 1_000_000_000_000_000)
    }
}

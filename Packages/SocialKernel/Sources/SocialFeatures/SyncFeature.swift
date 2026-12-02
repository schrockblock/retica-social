import Foundation
import ComposableArchitecture
import SocialKernel
import SocialStore

/// Who a published record goes to.
public enum Recipients {
    /// - `publicLog`: my friends (followers are a later plan).
    /// - `direct`: the other party.
    /// - `circle`: the roster's members; a `roster` record also goes to the members it removes, so
    ///   they learn of it. `book` is the book BEFORE the record is applied.
    /// Never me; sorted, no duplicates.
    public static func of(_ record: RecordEnvelope, me: IdentityHash, book: CircleBook,
                          friends: Set<IdentityHash>) -> [IdentityHash] {
        var out: Set<IdentityHash>
        switch record.scope {
        case .publicLog:
            out = friends
        case .direct:
            guard let parties = record.scope.parties else { return [] }
            out = [parties.low, parties.high]
        case let .circle(id):
            out = book.circles[id]?.members ?? []
            if record.kind == .roster, let roster = record.decode(RosterBody.self) {
                out.formUnion(roster.body.members)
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
@Reducer
public struct SyncFeature {
    /// How long nudges for one (scope, sender) coalesce into one pull.
    public static let nudgeCoalesceWindow: Duration = .milliseconds(300)
    /// Waits before the second and third pull attempts; after them, one other member is tried.
    public static let pullRetryBackoffs: [Duration] = [.seconds(1), .seconds(3)]
    /// The have-set window: a pull lists the ids I hold issued in the last 30 days.
    public static let haveWindowMilliseconds: UInt64 = 30 * 24 * 60 * 60 * 1000
    /// Records waiting for their roster, at most; the oldest is dropped first.
    public static let maxHeld = 500
    /// Unanswered nudges about unknown circles kept for a retry, at most.
    public static let maxAwaitingRoster = 64

    @ObservableState
    public struct State: Equatable {
        public var me: IdentityHash
        public var book: CircleBook
        /// Set by plan 4; empty until then.
        public var friends: Set<IdentityHash>
        /// Records that arrived before their circle's roster; bounded at `maxHeld`, oldest dropped.
        public var held: [RecordEnvelope]
        /// (scope, sender) pairs whose nudge coalescing window is open.
        public var pendingNudges: Set<NudgeKey> = []
        /// Nudges about a circle I do not know yet (it may be the roster that adds me) whose pull
        /// failed: the sender is the only one I know serves it, so it is asked again when it is
        /// next reachable. Bounded at `maxAwaitingRoster`, oldest dropped.
        public var awaitingRoster: [NudgeKey] = []

        public init(me: IdentityHash, book: CircleBook = CircleBook(), friends: Set<IdentityHash> = [],
                    held: [RecordEnvelope] = []) {
            self.me = me
            self.book = book
            self.friends = friends
            self.held = held
        }
    }

    public struct NudgeKey: Hashable, Sendable {
        public var scope: SocialKernel.Scope
        public var sender: IdentityHash
    }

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
        case delegate(Delegate)

        // Internal.
        case bookLoaded(CircleBook)
        case nudgeWindowClosed(NudgeKey, record: RecordID)
        /// A pull answered: the server's reply for `scope`.
        case pulled(SyncReply, scope: SocialKernel.Scope, from: IdentityHash)
        /// A pull of `scope` reached nobody (the server, its retries, and one other member).
        case pullFailed(SocialKernel.Scope, from: IdentityHash)

        @CasePathable
        public enum Delegate: Equatable, Sendable {
            /// Newly stored records: verified and authorized.
            case stored([RecordEnvelope])
        }
    }

    @Dependency(\.meshClient) var mesh
    @Dependency(\.recordStore) var recordStore
    @Dependency(\.continuousClock) var clock
    @Dependency(\.date.now) var now

    private enum CancelID { case incoming }

    public init() {}

    public var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {
            case .start:
                return .merge(
                    .run { [recordStore] send in
                        let rosters = try await recordStore.all([.roster]).compactMap { $0.decode(RosterBody.self) }
                        await send(.bookLoaded(CircleBook.rebuild(from: rosters)))
                    },
                    .run { [mesh, recordStore] _ in
                        await mesh.serve { request, requester in
                            await Self.respond(to: request, requester: requester, store: recordStore)
                        }
                    },
                    .run { [mesh] send in
                        for await event in mesh.incoming() {
                            await send(.mesh(event))
                        }
                    }
                    .cancellable(id: CancelID.incoming, cancelInFlight: true)
                )

            case let .bookLoaded(book):
                // A roster applied while the store was loading is kept when it is newer.
                var circles = book.circles
                for (id, circle) in state.book.circles where circle.revision > (circles[id]?.revision ?? 0) || circles[id] == nil {
                    circles[id] = circle
                }
                state.book = CircleBook(circles: circles)
                return fileHeld(&state, circles: Set(circles.keys))

            case let .publish(record):
                guard Authorization.mayWrite(record, book: state.book) else { return .none }
                let recipients = Recipients.of(record, me: state.me, book: state.book, friends: state.friends)
                if record.kind == .roster, let roster = record.decode(RosterBody.self) {
                    state.book.apply(roster)
                }
                return .concatenate(
                    store([record]),
                    .run { [mesh] _ in await mesh.deliver(record, recipients) }
                )

            case let .mesh(.recordReceived(bytes, _)):
                guard let record = RecordEnvelope(verifying: bytes) else { return .none }
                return accept([record], &state)

            case let .mesh(.nudged(scope, id, kind, sender)):
                guard sender != state.me,
                      !state.held.contains(where: { $0.id == id }),
                      Self.nudgeIsPlausible(scope: scope, kind: kind, sender: sender, me: state.me, book: state.book)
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
                var scopes = Self.sharedScopes(with: peer, state: state)
                // A circle they nudged me about while unreachable: ask again now.
                for key in state.awaitingRoster where key.sender == peer && !scopes.contains(key.scope) {
                    scopes.append(key.scope)
                }
                return .merge(scopes.map { .send(.pullScope($0, from: peer)) })

            case .mesh(.peerLost):
                return .none

            case .mesh(.transportOnline):
                return .send(.catchUp)

            case .catchUp:
                let targets = Self.readableScopes(state).map { scope in
                    (scope, Self.servers(of: scope, state: state))
                } + state.awaitingRoster.map { ($0.scope, [$0.sender]) }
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
                let nowMs = Self.millis(now)
                let since = nowMs > Self.haveWindowMilliseconds ? nowMs - Self.haveWindowMilliseconds : 0
                return .run { [mesh, recordStore, clock] send in
                    let have = (try? await recordStore.recordIDs(scope, since)) ?? []
                    let request = SyncRequest(scope: scope, have: have, since: since)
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

            case let .pulled(reply, scope, _):
                let records = reply.records
                    .compactMap(RecordEnvelope.init(verifying:))
                    .filter { $0.scope == scope }
                // Answered: whatever it held is in; nothing more to wait for from anyone.
                state.awaitingRoster.removeAll { $0.scope == scope }
                return accept(records, &state)

            case let .pullFailed(scope, server):
                guard case let .circle(id) = scope, state.book.circles[id] == nil else { return .none }
                let key = NudgeKey(scope: scope, sender: server)
                guard !state.awaitingRoster.contains(key) else { return .none }
                state.awaitingRoster.append(key)
                if state.awaitingRoster.count > Self.maxAwaitingRoster {
                    state.awaitingRoster.removeFirst(state.awaitingRoster.count - Self.maxAwaitingRoster)
                }
                return .none

            case let .friendsChanged(friends):
                state.friends = friends
                return .none

            case .delegate:
                return .none
            }
        }
    }

    // MARK: - Receiving

    /// Authorizes `records` against the book, applies rosters, holds what waits for a roster, files
    /// held records a roster admits, and stores the rest.
    private func accept(_ records: [RecordEnvelope], _ state: inout State) -> Effect<Action> {
        var toStore: [RecordEnvelope] = []
        var changed: Set<CircleID> = []
        var joined: [(CircleID, IdentityHash)] = []
        let ordered = records.sorted { ($0.issuedAt, $0.id) < ($1.issuedAt, $1.id) }
        for record in ordered where record.kind == .roster {
            guard Authorization.mayWrite(record, book: state.book),
                  let roster = record.decode(RosterBody.self) else { continue }
            toStore.append(record)
            let id = roster.body.circle
            let wasMember = state.book.circles[id]?.members.contains(state.me) ?? false
            if state.book.apply(roster) {
                changed.insert(id)
                if !wasMember, state.book.circles[id]?.members.contains(state.me) == true, record.author != state.me {
                    joined.append((id, record.author))
                }
            }
        }
        for record in ordered where record.kind != .roster {
            if Authorization.mayWrite(record, book: state.book) {
                toStore.append(record)
            } else if case let .circle(id) = record.scope, state.book.circles[id] == nil {
                hold(record, &state)
            }
        }
        // Joining a circle: fetch what it already holds from the owner who added me.
        let backfill: [Effect<Action>] = joined.map { .send(.pullScope(.circle($0.0), from: $0.1)) }
        return .merge([store(toStore), fileHeld(&state, circles: changed)] + backfill)
    }

    private func hold(_ record: RecordEnvelope, _ state: inout State) {
        guard !state.held.contains(where: { $0.id == record.id }) else { return }
        state.held.append(record)
        if state.held.count > Self.maxHeld {
            state.held.removeFirst(state.held.count - Self.maxHeld)
        }
    }

    /// Files held records of `circles` that are now writable; drops those whose circle is now known
    /// but refuses them.
    private func fileHeld(_ state: inout State, circles: Set<CircleID>) -> Effect<Action> {
        guard !circles.isEmpty, !state.held.isEmpty else { return .none }
        var filed: [RecordEnvelope] = []
        let book = state.book
        state.held.removeAll { record in
            guard case let .circle(id) = record.scope, circles.contains(id), book.circles[id] != nil
            else { return false }
            if Authorization.mayWrite(record, book: book) { filed.append(record) }
            return true
        }
        return store(filed)
    }

    /// Appends to the store and reports what was new.
    private func store(_ records: [RecordEnvelope]) -> Effect<Action> {
        guard !records.isEmpty else { return .none }
        let receivedAt = Self.millis(now)
        return .run { [recordStore] send in
            var stored: [RecordEnvelope] = []
            for record in records where (try? await recordStore.append(record, receivedAt)) == true {
                stored.append(record)
            }
            if !stored.isEmpty { await send(.delegate(.stored(stored))) }
        }
    }

    // MARK: - Serving

    /// The serve responder: the records in the requested scope that the requester lacks, issued at or
    /// after `since`, if `Authorization.mayRead` allows the requester; else an empty reply. The book
    /// is rebuilt from the rosters in the store, so it is never older than what this node holds.
    static func respond(to request: SyncRequest, requester: IdentityHash?, store: RecordStore) async -> SyncReply {
        guard let records = try? await store.records(request.scope) else { return .empty }
        var book = CircleBook()
        var rosters: [SignedRecord<RosterBody>] = []
        if case .circle = request.scope {
            rosters = records.filter { $0.kind == .roster }.compactMap { $0.decode(RosterBody.self) }
            book = CircleBook.rebuild(from: rosters)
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
        let missing = records.filter { $0.issuedAt >= request.since && !have.contains($0.id) }
        return capSyncReply(SyncReply(records: missing.map(\.bytes)))
    }

    // MARK: - Scopes

    /// Whether a nudge from `sender` about `scope` could name a record I may receive. A circle I do
    /// not know yet is plausible: the nudge may name the roster that adds me. So is a roster from
    /// the owner of a circle that dropped me: it may add me again.
    static func nudgeIsPlausible(scope: SocialKernel.Scope, kind: RecordKind, sender: IdentityHash, me: IdentityHash,
                                 book: CircleBook) -> Bool {
        switch scope {
        case let .publicLog(author):
            return sender == author
        case .direct:
            return Authorization.mayRead(scope, reader: me, book: book)
                && Authorization.mayRead(scope, reader: sender, book: book)
        case let .circle(id):
            guard let circle = book.circles[id] else { return true }
            if kind == .roster, sender == circle.owner, !circle.dissolved { return true }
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

    /// The scopes I share with `peer`: circles we are both in, and, for a friend, our direct log
    /// and their public log.
    static func sharedScopes(with peer: IdentityHash, state: State) -> [SocialKernel.Scope] {
        var scopes: [SocialKernel.Scope] = state.book.circles(containing: state.me)
            .filter { $0.members.contains(peer) }
            .map { .circle($0.id) }
        if state.friends.contains(peer) {
            scopes.append(.direct(state.me, peer))
            scopes.append(.publicLog(peer))
        }
        return scopes
    }

    /// Who may serve `scope` to me: its members other than me (circle), the other party (direct),
    /// the author then my friends (public log).
    static func servers(of scope: SocialKernel.Scope, state: State) -> [IdentityHash] {
        switch scope {
        case let .circle(id):
            return (state.book.circles[id]?.members ?? []).subtracting([state.me]).sorted()
        case .direct:
            guard let parties = scope.parties else { return [] }
            return [parties.low, parties.high].filter { $0 != state.me }
        case let .publicLog(author):
            return [author] + state.friends.subtracting([author, state.me]).sorted()
        }
    }

    static func millis(_ date: Date) -> UInt64 {
        UInt64(max(0, date.timeIntervalSince1970 * 1000))
    }
}

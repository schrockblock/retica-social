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
        /// Outbox rows proved delivered while this store runs. The row's delete is asynchronous, so
        /// this is what keeps a retry pass that starts right after the proof from resending it.
        /// Cleared past `maxOutboxSettled` (by then the deletes have long landed).
        public var outboxSettled: Set<OutboxKey> = []
        /// Rows handed to the mesh at publish while their recipient had no path, in publish order.
        /// The mesh keeps the newest `MeshClient.pathlessQueueDepth` per recipient and sends them
        /// when the path appears, so the recipient becoming reachable counts as their try.
        public var outboxQueued: [OutboxKey] = []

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

    /// One outbox row: a record I published and a recipient it is owed to.
    public struct OutboxKey: Hashable, Sendable {
        public var record: RecordID
        public var recipient: IdentityHash

        public init(record: RecordID, recipient: IdentityHash) {
            self.record = record
            self.recipient = recipient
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
        case delegate(Delegate)

        // Internal.
        case bookLoaded(CircleBook)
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

        @CasePathable
        public enum Delegate: Equatable, Sendable {
            /// Newly stored records: verified and authorized.
            case stored([RecordEnvelope])
        }
    }

    @Dependency(\.meshClient) var mesh
    @Dependency(\.recordStore) var recordStore
    @Dependency(\.outboxStore) var outbox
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
                    .run { [mesh, recordStore, outbox] _ in
                        await mesh.serve { request, requester in
                            await Self.respond(to: request, requester: requester, store: recordStore, outbox: outbox)
                        }
                    },
                    .run { [mesh] send in
                        for await event in mesh.incoming() {
                            await send(.mesh(event))
                        }
                    }
                    .cancellable(id: CancelID.incoming, cancelInFlight: true),
                    // Launch: whatever the last run left owed goes again (nothing it sent is still
                    // waiting in memory, so the retry gap does not apply).
                    outboxPass(state, launch: true)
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
                let createdAt = Self.millis(now)
                return .concatenate(
                    store([record]),
                    // Owed rows are written BEFORE the send: a crash between the two loses nothing.
                    .run { [mesh, outbox] send in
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
                return .merge(.send(.catchUp), scheduleOutboxRetry(peer: nil, flushed: []))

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
    ///
    /// An identified requester settles my outbox rows for every record it names in `have` and every
    /// record the reply serves it: either way it has them.
    static func respond(to request: SyncRequest, requester: IdentityHash?, store: RecordStore,
                        outbox: OutboxStore = .disabled) async -> SyncReply {
        let reply = await reply(to: request, requester: requester, store: store)
        if let requester {
            let served = reply.records.compactMap { RecordEnvelope(storedBytes: $0)?.id }
            let held = request.have + served
            if !held.isEmpty { try? await outbox.settle(held, requester) }
        }
        return reply
    }

    private static func reply(to request: SyncRequest, requester: IdentityHash?, store: RecordStore) async -> SyncReply {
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

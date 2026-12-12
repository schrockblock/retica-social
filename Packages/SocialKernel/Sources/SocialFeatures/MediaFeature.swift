import Foundation
import CryptoKit
import ComposableArchitecture
import SocialKernel
import SocialStore

/// Photos' one decision-maker: what to fetch, from whom, what to serve and what to evict. Screens
/// only report what is visible and read which blobs are held.
///
/// **Fetching.** A stored photo post asks for its thumbnails (`postStored`), a post on screen for
/// its `screen` size (`postsVisible`), an opened photo for `full` (`photoOpened`); when the post
/// lacks that tier the largest smaller one it has is used. A tier whose signed size is above this
/// version's cap for it is treated as absent. What scrolls off screen before its fetch starts is no
/// longer wanted.
///
/// **Seeding.** A photo post that came straight from its author in a large public group
/// (`postSeeded`, from `SyncFeature`'s `photoPostSeeded`) also asks for the `screen` size of each
/// photo, by the same tier rule as a post on screen, with the author as the source, whether or not
/// anyone looks: this phone is one of the post's first holders, and later viewers fetch from it.
/// Nothing when `MediaLimits.seedFetch` is off, the post is retracted (as reported, or as the store
/// holds it) or its author is blocked here. A seed want is not dropped when its post is off screen,
/// and it waits behind every other want: one for a post on screen, an opened photo or a thumbnail
/// is queued ahead of every waiting seed want, and a blob wanted as a seed that then comes on
/// screen or is opened moves up with it. Like `postStored`, it waits while thumbnails that came
/// with a pull are being stored, so a photo with no `screen` (whose thumbnail stands in) does not
/// fetch the thumbnail that came along. Otherwise it is an ordinary fetch.
///
/// Each wanted blob is fetched once at a time, at most
/// `MediaLimits.maxServing` at once (the plan fixes both "at once" numbers at 4; there is one
/// field). A fetch walks `BlobRules.candidates`, skipping people with no path; the tier's signed
/// size is the ceiling, and the bytes are stored only when they are no longer than it and their
/// SHA-256 is the blob id. A candidate that refuses, is busy, is unreachable or sends wrong bytes is
/// passed over. When nobody gave it: if someone was busy the walk is repeated after each of
/// `busyBackoffs`, outside the fetch slots; then the blob joins `failed`. A failed blob is tried
/// again when one of the people it asked becomes reachable, when the transport comes online, or on
/// a tap.
///
/// **Serving.** `start` registers the provider (`answer`): a blob is served only when this phone
/// holds the named record, it is a post that names the blob, its author is not blocked here and did
/// not retract it, the requester may read the post's scope, and the bytes are held. Every other
/// case is the same refusal. At most `maxServing` answers are worked out at once; the rest are
/// `.busy`.
///
/// **Keeping.** After someone else's blob is stored, `BlobRules.evictions` is run and what it names
/// is deleted. A retracted post's references are dropped (`unlink`), which deletes the blobs no
/// other post names. Blocking deletes nothing: serving refuses, eviction takes those first.
@Reducer
public struct MediaFeature {
    /// Waits before the walk over a blob's candidates is repeated because one of them was busy.
    public static let busyBackoffs: [Duration] = [.seconds(2), .seconds(5), .seconds(15)]
    /// A blob on screen is marked shown (`BlobStore.touch`) at most this often, in milliseconds.
    static let touchEveryMilliseconds: UInt64 = 60_000
    /// How long the readers of a scope, worked out from the store, are reused, in milliseconds.
    static let readersFreshMilliseconds: UInt64 = 30_000
    /// Photo posts remembered (author, scope, photos) so that scrolling reads nothing; past this
    /// the memory is emptied.
    static let maxRememberedPosts = 500

    @ObservableState
    public struct State: Equatable {
        /// Blobs whose bytes are in the blob store.
        public var held: Set<BlobID> = []
        /// Blobs being fetched, with progress from 0 to 1.
        public var fetching: [BlobID: Double] = [:]
        /// Blobs every candidate failed to give; retried when one becomes reachable, or on a tap.
        public var failed: Set<BlobID> = []

        // Bookkeeping; nothing a screen reads.

        /// Every blob wanted and not yet held: waiting for a slot (`queue`), being fetched
        /// (`fetching`), waiting out a busy backoff, or `failed`.
        var wants: [BlobID: Want] = [:]
        /// Wanted blobs waiting for a fetch slot, next first.
        var queue: [BlobID] = []
        /// Whom each blob's last walk would ask, for `peerReachable`.
        var asked: [BlobID: [IdentityHash]] = [:]
        /// Photo posts already read from the store.
        var posts: [RecordID: Post] = [:]
        /// Posts I was told are retracted: never fetched for again.
        var retracted: Set<RecordID> = []
        /// (blob, record) pairs known to be referenced in the blob store.
        var linked: Set<Link> = []
        /// When each blob was last marked shown.
        var touched: [BlobID: UInt64] = [:]
        /// The readers of a scope and when they were worked out.
        var readers: [SocialKernel.Scope: Readers] = [:]
        /// `thumbsArrived` batches still being stored; `postStored` waits for them.
        var thumbsStoring = 0
        /// `postStored` that arrived while thumbnails were being stored.
        var waitingPosts: [WaitingPost] = []

        public init(held: Set<BlobID> = [], fetching: [BlobID: Double] = [:], failed: Set<BlobID> = []) {
            self.held = held
            self.fetching = fetching
            self.failed = failed
        }
    }

    /// Which size a blob is wanted at.
    public enum Purpose: Equatable, Sendable {
        /// With the post; `source` is the peer the post came from.
        case thumb(source: IdentityHash?)
        case screen
        /// The photo at `index` was opened.
        case full(index: Int)
        /// The `screen` size of a post this phone is a seed for, from its author first.
        case seed
    }

    /// A photo post as the store holds it.
    public struct Post: Equatable, Sendable {
        var record: RecordID
        var author: IdentityHash
        var scope: SocialKernel.Scope
        var media: [MediaItem]
    }

    /// One blob to fetch for one post.
    struct Want: Equatable, Sendable {
        var blob: BlobID
        var record: RecordID
        var tier: String
        /// The tier's signed size: the most bytes accepted.
        var maxBytes: Int
        var author: IdentityHash
        var scope: SocialKernel.Scope
        var source: IdentityHash?
        /// Wanted only while its post is on screen: dropped from the queue when it scrolls away.
        var screen: Bool
        /// Wanted only as a seed: queued behind every other want.
        var seed = false
        /// Busy rounds already waited out.
        var rounds = 0
    }

    struct Link: Hashable, Sendable {
        var blob: BlobID
        var record: RecordID
    }

    struct Readers: Equatable, Sendable {
        var people: Set<IdentityHash>
        var at: UInt64
    }

    struct WaitingPost: Equatable, Sendable {
        var record: RecordID
        var from: IdentityHash?
        /// A `postSeeded`, not a `postStored`.
        var seed = false
    }

    public enum Action: Equatable {
        /// Load what is held and start serving.
        case start
        /// A post with photos was stored; `from` is the peer it came from. Fetches its thumbnails.
        case postStored(RecordID, from: IdentityHash?)
        /// A stored photo post came straight from its author in a large public group: this phone
        /// is a seed. Fetches `screen` for each photo, whether or not it is on screen.
        case postSeeded(RecordID)
        /// The photo posts on screen, followed by the next `MediaLimits.prefetchBelow` photo posts
        /// below them (the caller adds those). Fetches `screen` for each.
        case postsVisible([RecordID])
        /// A photo was opened in the viewer. Fetches `full`.
        case photoOpened(RecordID, index: Int)
        case retryTapped(BlobID)
        case retracted(RecordID)
        case blocked(IdentityHash)
        case peerReachable(IdentityHash)
        case transportOnline
        /// Blobs that came with a pull (`SyncReply.blobs`).
        case thumbsArrived([Data])
        case fetched(BlobID)
        case fetchFailed(BlobID)
        case progressed(BlobID, Double)
        case delegate(Delegate)

        // Internal.

        /// What the blob store holds, read just now.
        case heldLoaded(Set<BlobID>)
        /// The posts asked about, as the store holds them (those that are photo posts).
        case resolved(Purpose, [Post])
        /// The people a blob's walk asks, in order.
        case asking(BlobID, [IdentityHash])
        case readersLoaded(SocialKernel.Scope, Set<IdentityHash>)
        /// Nobody gave the blob and someone was busy: wait, then walk again.
        case fetchDeferred(BlobID)
        case retryDue(BlobID)
        /// A `thumbsArrived` batch is in the store: these blobs were kept.
        case thumbsStored([BlobID])
        case evicted([BlobID])

        @CasePathable
        public enum Delegate: Equatable, Sendable {
            /// I published a post with photos: keep the mesh running for `MediaLimits.postHold` if
            /// the app goes to the background, so readers can fetch them.
            case holdForPhotoPost
        }
    }

    @Dependency(\.meshClient) var mesh
    @Dependency(\.recordStore) var recordStore
    @Dependency(\.blobStore) var blobStore
    @Dependency(\.blockedPeople) var blockedPeople
    @Dependency(\.signer) var signer
    @Dependency(\.mediaLimits) var limits
    @Dependency(\.continuousClock) var clock
    @Dependency(\.date.now) var now

    enum CancelID: Hashable {
        case fetch(BlobID)
        case retry(BlobID)
    }

    public init() {}

    public var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {
            case .start:
                return .merge(
                    .run { [blobStore] send in await send(.heldLoaded(await blobStore.held())) },
                    .run { [mesh, recordStore, blobStore, blockedPeople, limits] _ in
                        let serving = LockIsolated(0)
                        await mesh.serveBlobs { blob, record, requester in
                            let admitted = serving.withValue { count -> Bool in
                                guard count < limits.maxServing else { return false }
                                count += 1
                                return true
                            }
                            guard admitted else { return .busy }
                            defer { serving.withValue { $0 -= 1 } }
                            return await Self.answer(blob: blob, record: record, requester: requester,
                                                     records: recordStore, blobs: blobStore,
                                                     blocked: blockedPeople.current)
                        }
                    })

            case let .heldLoaded(held):
                state.held = held
                state.failed.subtract(held)
                state.linked = state.linked.filter { held.contains($0.blob) }
                state.touched = state.touched.filter { held.contains($0.key) }
                let arrived = state.wants.keys.filter { held.contains($0) && state.fetching[$0] == nil }
                return .merge(forget(arrived, &state), pump(&state))

            case let .postStored(record, from):
                guard !state.retracted.contains(record) else { return .none }
                guard state.thumbsStoring == 0 else {
                    state.waitingPosts.append(WaitingPost(record: record, from: from))
                    return .none
                }
                return resolve([record], for: .thumb(source: from), &state)

            case let .postSeeded(record):
                guard limits.seedFetch, !state.retracted.contains(record) else { return .none }
                guard state.thumbsStoring == 0 else {
                    state.waitingPosts.append(WaitingPost(record: record, from: nil, seed: true))
                    return .none
                }
                return resolve([record], for: .seed, &state)

            case let .postsVisible(records):
                // What scrolled away no longer waits for a slot.
                let visible = Set(records)
                let gone = state.queue.filter { blob in
                    guard let want = state.wants[blob] else { return true }
                    return want.screen && !visible.contains(want.record)
                }
                let dropped = forget(gone, &state)
                return .merge(dropped, resolve(records, for: .screen, &state))

            case let .photoOpened(record, index):
                return resolve([record], for: .full(index: index), &state)

            case let .resolved(purpose, posts):
                return want(posts, for: purpose, &state)

            case let .retryTapped(blob):
                return retry([blob], &state)

            case let .peerReachable(peer):
                return retry(state.failed.filter { state.asked[$0]?.contains(peer) == true }.sorted(by: Self.byBytes),
                             &state)

            case .transportOnline:
                return retry(state.failed.sorted(by: Self.byBytes), &state)

            case let .retracted(record):
                state.retracted.insert(record)
                state.posts[record] = nil
                state.waitingPosts.removeAll { $0.record == record }
                state.linked = state.linked.filter { $0.record != record }
                let dropped = forget(state.wants.values.filter { $0.record == record }.map(\.blob), &state)
                return .merge(
                    dropped,
                    pump(&state),
                    .run { [blobStore] send in
                        await blobStore.unlink(record)
                        await send(.heldLoaded(await blobStore.held()))
                    })

            case let .blocked(person):
                // Nothing held is deleted; what was still wanted from their posts is not fetched.
                state.readers = [:]
                let dropped = forget(state.wants.values.filter { $0.author == person }.map(\.blob), &state)
                return .merge(dropped, pump(&state))

            case let .thumbsArrived(blobs):
                guard !blobs.isEmpty else { return .none }
                state.thumbsStoring += 1
                let me = signer.identity
                let nowMs = Self.millis(now)
                return .run { [recordStore, blobStore, blockedPeople, limits] send in
                    let stored = await Self.storeThumbs(blobs, me: me, records: recordStore, blobs: blobStore,
                                                        blocked: blockedPeople.current, limits: limits, now: nowMs)
                    await send(.thumbsStored(stored))
                    if !stored.isEmpty, let evicted = await Self.evict(blobStore, blockedPeople.current, limits) {
                        await send(.evicted(evicted))
                    }
                }

            case let .thumbsStored(blobs):
                state.held.formUnion(blobs)
                state.failed.subtract(blobs)
                let arrived = forget(blobs.filter { state.fetching[$0] == nil }, &state)
                state.thumbsStoring = max(0, state.thumbsStoring - 1)
                var effects = [arrived, pump(&state)]
                if state.thumbsStoring == 0 {
                    let waiting = state.waitingPosts
                    state.waitingPosts = []
                    for post in waiting where !state.retracted.contains(post.record) {
                        effects.append(resolve([post.record], for: post.seed ? .seed : .thumb(source: post.from), &state))
                    }
                }
                return .merge(effects)

            case let .fetched(blob):
                state.fetching[blob] = nil
                state.failed.remove(blob)
                state.held.insert(blob)
                if let want = state.wants[blob] {
                    state.linked.insert(Link(blob: blob, record: want.record))
                    state.touched[blob] = Self.millis(now)
                }
                state.wants[blob] = nil
                state.asked[blob] = nil
                state.queue.removeAll { $0 == blob }
                return pump(&state)

            case let .fetchFailed(blob):
                state.fetching[blob] = nil
                guard state.wants[blob] != nil else { return pump(&state) }
                state.wants[blob]?.rounds = 0
                state.failed.insert(blob)
                return pump(&state)

            case let .fetchDeferred(blob):
                state.fetching[blob] = nil
                guard let want = state.wants[blob] else { return pump(&state) }
                guard want.rounds < Self.busyBackoffs.count else {
                    state.wants[blob]?.rounds = 0
                    state.failed.insert(blob)
                    return pump(&state)
                }
                let wait = Self.busyBackoffs[want.rounds]
                state.wants[blob]?.rounds += 1
                return .merge(
                    pump(&state),
                    .run { [clock] send in
                        try await clock.sleep(for: wait)
                        await send(.retryDue(blob))
                    }
                    .cancellable(id: CancelID.retry(blob), cancelInFlight: true))

            case let .retryDue(blob):
                guard state.wants[blob] != nil, !state.held.contains(blob), state.fetching[blob] == nil,
                      !state.failed.contains(blob), !state.queue.contains(blob) else { return .none }
                enqueue(blob, &state)
                return pump(&state)

            case let .progressed(blob, value):
                if state.fetching[blob] != nil { state.fetching[blob] = min(max(value, 0), 1) }
                return .none

            case let .asking(blob, people):
                if state.wants[blob] != nil { state.asked[blob] = people }
                return .none

            case let .readersLoaded(scope, people):
                state.readers[scope] = Readers(people: people, at: Self.millis(now))
                return .none

            case let .evicted(blobs):
                state.held.subtract(blobs)
                let gone = Set(blobs)
                state.linked = state.linked.filter { !gone.contains($0.blob) }
                for blob in blobs { state.touched[blob] = nil }
                return .none

            case .delegate:
                return .none
            }
        }
    }

    // MARK: - Wanting

    /// Reads the posts not yet remembered from the store and reports them all, in order, as
    /// `resolved`. For thumbnails (a post no screen has vetted) the store is also asked what it
    /// holds, since the composer stores my own photos without telling this feature, and a post its
    /// author already retracted is left out. A seeded post read from the store is checked for a
    /// retract the same way (a remembered one was checked when its thumbnails were wanted).
    private func resolve(_ records: [RecordID], for purpose: Purpose, _ state: inout State) -> Effect<Action> {
        let wanted = records.filter { !state.retracted.contains($0) }
        guard !wanted.isEmpty else { return .none }
        let known = state.posts
        let isThumb: Bool
        if case .thumb = purpose { isThumb = true } else { isThumb = false }
        let vets = isThumb || purpose == .seed
        if !isThumb, wanted.allSatisfy({ known[$0] != nil }) {
            return want(wanted.compactMap { known[$0] }, for: purpose, &state)
        }
        let maxPhotos = limits.maxPhotos
        return .run { [recordStore, blobStore] send in
            var posts: [Post] = []
            for id in wanted {
                if let post = known[id] {
                    posts.append(post)
                    continue
                }
                guard let record = try? await recordStore.record(id), record.kind == .post,
                      let body = record.decode(PostBody.self)?.body, !body.media.isEmpty,
                      body.media.count <= maxPhotos, body.media.allSatisfy(\.isValid)
                else { continue }
                if vets, await Self.isRetracted(record, records: recordStore) != false { continue }
                posts.append(Post(record: id, author: record.author, scope: record.scope, media: body.media))
            }
            if isThumb { await send(.heldLoaded(await blobStore.held())) }
            if !posts.isEmpty { await send(.resolved(purpose, posts)) }
        }
    }

    /// For each post, the blobs `purpose` needs: the held ones are referenced (and, when shown,
    /// marked shown), the others queued (unless already wanted or failed). My own post, newly
    /// published, asks for the background hold. A seed of a post by someone I blocked wants nothing.
    private func want(_ posts: [Post], for purpose: Purpose, _ state: inout State) -> Effect<Action> {
        let me = signer.identity
        let nowMs = Self.millis(now)
        if state.posts.count + posts.count > Self.maxRememberedPosts { state.posts = [:] }
        var effects: [Effect<Action>] = []
        var toLink: [Want] = []
        var toTouch: [BlobID] = []
        for post in posts where !state.retracted.contains(post.record) {
            state.posts[post.record] = post
            var items = Array(post.media.enumerated())
            var source: IdentityHash?
            var front = false
            var shown = true
            switch purpose {
            case let .thumb(from):
                source = from
                shown = false
                if from == nil, post.author == me { effects.append(.send(.delegate(.holdForPhotoPost))) }
            case .screen:
                break
            case let .full(index):
                items = items.filter { $0.offset == index }
                front = true
            case .seed:
                if blockedPeople.contains(post.author) { continue }
                source = post.author
                shown = false
            }
            for (_, item) in items {
                guard let tier = Self.tier(of: item, for: purpose, limits: limits) else { continue }
                let want = Want(blob: tier.hash, record: post.record, tier: tier.name, maxBytes: tier.size,
                                author: post.author, scope: post.scope, source: source, screen: purpose == .screen,
                                seed: purpose == .seed)
                if state.held.contains(tier.hash) {
                    if state.linked.insert(Link(blob: tier.hash, record: post.record)).inserted { toLink.append(want) }
                    if !shown { continue }
                    if nowMs >= (state.touched[tier.hash] ?? 0) + Self.touchEveryMilliseconds {
                        state.touched[tier.hash] = nowMs
                        toTouch.append(tier.hash)
                    }
                    continue
                }
                if let existing = state.wants[tier.hash] {
                    // Already wanted (a failed one waits for a retry). Seeded: now wanted whether
                    // or not it is on screen. Wanted any other way: no longer behind the seeds, and
                    // an opened photo jumps the queue.
                    if purpose == .seed {
                        state.wants[tier.hash]?.screen = false
                        continue
                    }
                    if existing.seed { state.wants[tier.hash]?.seed = false }
                    if existing.seed || front, let at = state.queue.firstIndex(of: tier.hash) {
                        state.queue.remove(at: at)
                        if front {
                            state.queue.insert(tier.hash, at: 0)
                            state.wants[tier.hash]?.screen = false
                        } else {
                            enqueue(tier.hash, &state)
                        }
                    }
                    continue
                }
                state.wants[tier.hash] = want
                if front { state.queue.insert(tier.hash, at: 0) } else { enqueue(tier.hash, &state) }
            }
        }
        if !toLink.isEmpty || !toTouch.isEmpty {
            effects.append(.run { [blobStore, toLink, toTouch] _ in
                for want in toLink where !(await blobStore.refs(want.blob)).contains(want.record) {
                    guard let bytes = await blobStore.data(want.blob) else { continue }
                    _ = try? await blobStore.put(bytes, want.tier, want.record, want.author, want.author == me)
                }
                for blob in toTouch { await blobStore.touch(blob, nowMs) }
            })
        }
        effects.append(pump(&state))
        return .merge(effects)
    }

    /// The tier of `item` that `purpose` fetches: the named one, or the largest smaller one the
    /// photo has (thumbnails: `thumb` only). A tier name this version does not know, and a tier
    /// whose signed size is above this version's cap for it, are never fetched.
    static func tier(of item: MediaItem, for purpose: Purpose, limits: MediaLimits) -> MediaTier? {
        let specs: [TierSpec]
        switch purpose {
        case .thumb: specs = [limits.thumb]
        case .screen, .seed: specs = [limits.thumb, limits.screen]
        case .full: specs = limits.tiers
        }
        return specs.reversed().lazy
            .compactMap { spec in item.tier(spec.name).flatMap { $0.size <= spec.maxBytes ? $0 : nil } }
            .first
    }

    /// Starts fetches for queued blobs while slots are free.
    private func pump(_ state: inout State) -> Effect<Action> {
        var effects: [Effect<Action>] = []
        while state.fetching.count < limits.maxServing, !state.queue.isEmpty {
            let blob = state.queue.removeFirst()
            guard let want = state.wants[blob], !state.held.contains(blob), state.fetching[blob] == nil else { continue }
            state.fetching[blob] = 0
            effects.append(fetch(want, state))
        }
        return .merge(effects)
    }

    /// Puts a wanted blob in the queue: a seed want last, any other ahead of every seed want.
    private func enqueue(_ blob: BlobID, _ state: inout State) {
        if state.wants[blob]?.seed == true {
            state.queue.append(blob)
            return
        }
        let at = state.queue.firstIndex { state.wants[$0]?.seed == true } ?? state.queue.endIndex
        state.queue.insert(blob, at: at)
    }

    /// Drops these blobs from everything wanted, stopping a fetch or a wait in progress.
    private func forget(_ blobs: [BlobID], _ state: inout State) -> Effect<Action> {
        guard !blobs.isEmpty else { return .none }
        var effects: [Effect<Action>] = []
        for blob in blobs {
            state.wants[blob] = nil
            state.asked[blob] = nil
            state.failed.remove(blob)
            state.queue.removeAll { $0 == blob }
            if state.fetching[blob] != nil {
                state.fetching[blob] = nil
                effects.append(.cancel(id: CancelID.fetch(blob)))
            }
            effects.append(.cancel(id: CancelID.retry(blob)))
        }
        return .merge(effects)
    }

    /// Failed blobs go back in the queue, with their busy rounds afresh.
    private func retry(_ blobs: [BlobID], _ state: inout State) -> Effect<Action> {
        for blob in blobs where state.failed.contains(blob) && state.wants[blob] != nil {
            state.failed.remove(blob)
            state.wants[blob]?.rounds = 0
            if !state.queue.contains(blob) { enqueue(blob, &state) }
        }
        return pump(&state)
    }

    // MARK: - Fetching

    /// One walk over `want`'s candidates. Ends as `fetched`, `fetchDeferred` (someone was busy) or
    /// `fetchFailed`.
    private func fetch(_ want: Want, _ state: State) -> Effect<Action> {
        let me = signer.identity
        let nowMs = Self.millis(now)
        var fresh: Set<IdentityHash>?
        if let cached = state.readers[want.scope], nowMs < cached.at + Self.readersFreshMilliseconds {
            fresh = cached.people
        }
        let known = fresh
        return .run { [mesh, recordStore, blobStore, blockedPeople, limits] send in
            let mine = want.author == me
            // Already here (the composer stored it, or another post brought it): reference it.
            if let bytes = await blobStore.data(want.blob) {
                _ = try? await blobStore.put(bytes, want.tier, want.record, want.author, mine)
                await send(.fetched(want.blob))
                return
            }
            var readers = known
            if readers == nil {
                let loaded = await Self.readers(of: want.scope, author: want.author, me: me, records: recordStore)
                await send(.readersLoaded(want.scope, loaded))
                readers = loaded
            }
            let candidates = BlobRules.candidates(blob: want.blob, source: want.source, author: want.author,
                                                  readers: readers ?? [], me: me, blocked: blockedPeople.current,
                                                  limits: limits)
            await send(.asking(want.blob, candidates))
            var busy = false
            for candidate in candidates {
                guard await mesh.hasPath(candidate) else { continue }
                let progress = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let reporting = Task {
                    for await value in progress.stream { await send(.progressed(want.blob, value)) }
                }
                let outcome: Result<Data, any Error>
                do {
                    let bytes = try await mesh.fetchBlob(want.blob, want.record, candidate, want.maxBytes) { done, total in
                        progress.continuation.yield(total > 0 ? Double(done) / Double(total) : 0)
                    }
                    outcome = .success(bytes)
                } catch {
                    outcome = .failure(error)
                }
                progress.continuation.finish()
                await reporting.value
                try Task.checkCancellation()
                switch outcome {
                case let .failure(error):
                    if error as? BlobFetchError == .busy { busy = true }
                    continue
                case let .success(bytes):
                    // The mesh checked both; this feature is what stores, so it checks again.
                    guard bytes.count <= want.maxBytes, Data(SHA256.hash(data: bytes)) == want.blob else { continue }
                    guard (try? await blobStore.put(bytes, want.tier, want.record, want.author, mine)) != nil else {
                        await send(.fetchFailed(want.blob))
                        return
                    }
                    await blobStore.touch(want.blob, nowMs)
                    await send(.fetched(want.blob))
                    if !mine, let evicted = await Self.evict(blobStore, blockedPeople.current, limits) {
                        await send(.evicted(evicted))
                    }
                    return
                }
            }
            await send(busy ? .fetchDeferred(want.blob) : .fetchFailed(want.blob))
        }
        .cancellable(id: CancelID.fetch(want.blob), cancelInFlight: true)
    }

    /// Deletes what `BlobRules.evictions` names; the ids deleted, nil when there were none.
    static func evict(_ blobs: BlobStore, _ blocked: Set<IdentityHash>, _ limits: MediaLimits) async -> [BlobID]? {
        let evictions = BlobRules.evictions(await blobs.rows(), blockedAuthors: blocked, budget: limits.cacheBudgetBytes)
        guard !evictions.isEmpty else { return nil }
        await blobs.delete(evictions)
        return evictions
    }

    /// Everyone who may read `scope`, as the store's records say: a circle's participants; the two
    /// parties of a direct scope; for a public log, its author, me and my friends (the people I
    /// know hold it).
    static func readers(of scope: SocialKernel.Scope, author: IdentityHash, me: IdentityHash,
                        records: RecordStore) async -> Set<IdentityHash> {
        switch scope {
        case let .circle(id):
            let all = (try? await records.records(scope)) ?? []
            let rosters = all.filter { $0.kind == .roster }.compactMap { $0.decode(RosterBody.self) }
            let membership = all.filter { SyncFeature.membershipKinds.contains($0.kind) }
            return CircleBook.rebuild(from: rosters, membership: membership).participants(of: id)
        case .direct:
            guard let parties = scope.parties else { return [author, me] }
            return [parties.low, parties.high]
        case let .publicLog(owner):
            let ties = (try? await records.all([.friendRequest, .friendAccept, .unfriend])) ?? []
            return FriendBook.rebuild(me: me, from: ties).friends.union([owner, me])
        }
    }

    // MARK: - Thumbnails that came with a pull

    /// Stores each of `blobs` that is the `thumb` of a post in the store (the newest post naming
    /// it), no longer than its signed size and this version's thumbnail cap, by an author not in
    /// `blocked`. The rest are dropped. Returns the ids stored.
    static func storeThumbs(_ blobs: [Data], me: IdentityHash, records: RecordStore, blobs store: BlobStore,
                            blocked: Set<IdentityHash>, limits: MediaLimits, now: UInt64) async -> [BlobID] {
        var arrived: [BlobID: Data] = [:]
        for bytes in blobs where !bytes.isEmpty && bytes.count <= limits.thumb.maxBytes {
            arrived[Data(SHA256.hash(data: bytes))] = bytes
        }
        guard !arrived.isEmpty else { return [] }
        var stored: [BlobID] = []
        let posts = (try? await records.all([.post])) ?? []
        for post in posts.reversed() {
            if arrived.isEmpty { break }
            guard !blocked.contains(post.author), let body = post.decode(PostBody.self)?.body else { continue }
            for item in body.media {
                guard let tier = item.tier(limits.thumb.name), let bytes = arrived[tier.hash],
                      bytes.count <= tier.size else { continue }
                arrived[tier.hash] = nil
                guard (try? await store.put(bytes, tier.name, post.id, post.author, post.author == me)) != nil
                else { continue }
                stored.append(tier.hash)
            }
        }
        return stored
    }

    // MARK: - Serving

    /// The answer to one blob request: the bytes only when I hold `record`, it is a post naming
    /// `blob` in one of its tiers, its author is not in `blocked` and has not retracted it, an open
    /// circle has not banned its author, `requester` may read its scope
    /// (`Authorization.mayRead` over the circle as the stored rosters and bans give it), and the
    /// bytes are in the blob store. Anything else, a store error included, is `.refused`.
    static func answer(blob: BlobID, record: RecordID, requester: IdentityHash?,
                       records: RecordStore, blobs: BlobStore, blocked: Set<IdentityHash>) async -> BlobAnswer {
        guard blob.count == 32,
              let post = try? await records.record(record), post.kind == .post,
              !blocked.contains(post.author),
              let body = post.decode(PostBody.self)?.body,
              body.media.contains(where: { item in item.tiers.contains { $0.hash == blob } }),
              let stamps = try? await records.stamps(post.scope, 0),
              await isRetracted(post, stamps: stamps, records: records) == false
        else { return .refused }
        var book = CircleBook()
        if case let .circle(id) = post.scope {
            var rosters: [SignedRecord<RosterBody>] = []
            var bans: [RecordEnvelope] = []
            for stamp in stamps where stamp.kind == .roster || stamp.kind == .ban {
                guard let found = try? await records.record(stamp.id) else { return .refused }
                if stamp.kind == .ban { bans.append(found) } else if let roster = found.decode(RosterBody.self) { rosters.append(roster) }
            }
            book = CircleBook.rebuild(from: rosters, membership: bans)
            if book.circles[id]?.kind == .open, book.isBanned(post.author, in: id) { return .refused }
        }
        guard Authorization.mayRead(post.scope, reader: requester, book: book),
              let bytes = await blobs.data(blob) else { return .refused }
        return .bytes(bytes)
    }

    /// Whether `post`'s own author retracted it in its scope (the feed fold's rule); nil when the
    /// store could not be read.
    static func isRetracted(_ post: RecordEnvelope, records: RecordStore) async -> Bool? {
        guard let stamps = try? await records.stamps(post.scope, 0) else { return nil }
        return await isRetracted(post, stamps: stamps, records: records)
    }

    static func isRetracted(_ post: RecordEnvelope, stamps: [RecordStamp], records: RecordStore) async -> Bool? {
        for stamp in stamps where stamp.kind == .retract {
            guard let retract = try? await records.record(stamp.id) else { return nil }
            if retract.author == post.author, retract.scope == post.scope,
               retract.decode(RetractBody.self)?.body.target == post.id { return true }
        }
        return false
    }

    // MARK: - Helpers

    static func byBytes(_ a: BlobID, _ b: BlobID) -> Bool { a.lexicographicallyPrecedes(b) }

    static func millis(_ date: Date) -> UInt64 {
        UInt64(max(0, date.timeIntervalSince1970 * 1000))
    }
}

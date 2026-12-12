import Foundation
import CryptoKit
import Testing
import ComposableArchitecture
import SocialKernel
import SocialStore
import SocialMeshTestSupport
@testable import SocialFeatures

// Promises (photos design):
//  1. "A photo I should see is fetched from someone who has it, at the size the screen needs and
//     no larger, and only real bytes of that photo are ever kept."
//  2. "My phone gives a photo only to someone who may read its post, and never one that was taken
//     back or whose author I blocked; a refusal looks the same whatever the reason."
//
// Real here: `MediaFeature` (its reducer and effects), the live `RecordStore` over an in-memory
// database, the in-memory `BlobStore`, `BlobRules`, `Authorization`, and `InMemoryFabric` carrying
// the blob requests between phones. Fakes: the other phones' providers (a table of bytes), the
// clock, and in two tests a mesh that hands back wrong bytes (the fabric refuses those itself, so
// the feature's own check would otherwise never run).
//
// The group: `owner` (who writes the posts), me, `bea`, `cal`. 4 readers, so the author is asked
// first unless `authorFirstUpTo` is shrunk.
//
// FETCHING
// | What happens                                   | Who holds it          | expected                                              | test |
// |------------------------------------------------|-----------------------|-------------------------------------------------------|------|
// | a post with two photos is stored               | author                | both thumbs fetched and stored for that post; nothing larger asked | aStoredPostFetchesItsThumb |
// | its thumb came with the pull (and a stray blob)| author                | stored from the pull, the stray dropped, no fetch for it; the other thumb is fetched | aThumbThatCameWithThePullIsNotFetchedAgain |
// | the post is on screen                          | author                | `screen` fetched; `full` never                        | visibleFetchesScreenAndNeverFull |
// | photo 2 of 2 is opened                         | author                | that photo's `full` only                              | openingFetchesFull |
// | a photo with one tier is shown and opened      | author                | its one tier, once                                    | aPostWithOnlyOneTierUsesIt |
// | a photo with thumb and screen is opened        | author                | `screen`                                              | aPostWithOnlyOneTierUsesIt |
// | `full` is signed above the 1,000,000 cap       | author                | `screen` is fetched instead; that `full` never        | aTierSignedAboveItsCapIsNeverFetched |
// | scope of 4, `authorFirstUpTo` 4 (at the limit) | nobody                | asked: author, source, other                          | candidatesAreTriedInOrder |
// | the same, the source holds it                  | source                | asked: author, source; then it stops                  | candidatesAreTriedInOrder |
// | scope of 4, `authorFirstUpTo` 3 (one above)    | author                | asked: source, other, author                          | inALargeScopeTheSourceIsAskedFirstAndTheAuthorLast |
// | a candidate has no path                        | source (offline)      | it is skipped, the rest are asked                     | aFailedBlobRetriesWhenItsCandidateBecomesReachable |
// | the author is busy                             | source                | the source is asked next and gives it                 | busyMovesOn |
// | the author is always busy, nobody else has it  | nobody                | 1 + 3 walks (after 2 s, 5 s, 15 s), then failed       | everyoneBusyIsAskedAgainThreeTimesThenFails |
// | the author hands back other bytes              | source                | nothing of them is stored; the source's are           | wrongBytesMoveOnAndNothingIsStored |
// | everyone hands back other bytes                | nobody honest         | failed; the store holds nothing                       | wrongBytesMoveOnAndNothingIsStored |
// | everyone refuses                               | nobody                | failed; each asked exactly once                       | allCandidatesFailingMarksItFailed |
// | then someone who was NOT asked becomes reachable | -                   | nothing is asked                                      | aFailedBlobRetriesWhenItsCandidateBecomesReachable |
// | then a candidate becomes reachable             | that candidate        | walked again; fetched                                 | aFailedBlobRetriesWhenItsCandidateBecomesReachable |
// | the transport comes online                     | author (now)          | every failed blob is walked again                     | transportOnlineRetriesEveryFailedBlob |
// | a failed photo is tapped                       | author (now)          | that one is walked again, the other is not            | aTapRetriesOne |
// | 4, 5, 6 photos at once, the holder slow        | author                | 4, 4, 4 in flight; the rest wait; all arrive          | noMoreThanFourFetchesAtOnce |
// | three posts visible, one fetch slot, then only the third is | author   | the second is never asked for                         | scrollingAwayDropsWhatStillWaited |
// | the store goes over budget by a put            | -                     | the least recently shown of other people's goes; mine stays | overBudgetEvictsAfterAPut |
// | the store is exactly at budget after a put     | -                     | nothing goes                                          | overBudgetEvictsAfterAPut |
// | a held photo is on screen                      | me                    | marked shown once, not again within a minute          | showingAHeldPhotoMarksItShownOncePerMinute |
// | I publish a photo post                         | me (composer stored it) | the hold is asked for; nothing is fetched           | myOwnPostAsksForTheHold |
// | someone else's post is stored with no source   | author                | no hold                                               | myOwnPostAsksForTheHold |
// | a blocked author's photo was still wanted      | -                     | dropped: not asked for when the transport returns     | blockingDropsWhatWasStillWanted |
//
// SEEDING (`postSeeded`: a photo post came straight from its author in a large public group)
// | What happens                                   | Who holds it          | expected                                              | test |
// |------------------------------------------------|-----------------------|-------------------------------------------------------|------|
// | a post of three photos is seeded: one with screen, one thumb only (held), one whose screen another post brought | author | that one screen asked for, of the author first though the scope is large; the held ones referenced; `full` never | aSeededPostFetchesTheScreenSizeOfEachPhoto |
// | `seedFetch` off                                | author                | nothing asked                                         | noSeedFetchWhenOffRetractedOrBlocked |
// | the post was reported retracted                | author                | nothing asked                                         | noSeedFetchWhenOffRetractedOrBlocked |
// | its retract is in the store, not yet reported  | author                | nothing asked                                         | noSeedFetchWhenOffRetractedOrBlocked |
// | its author is blocked                          | others refuse         | nobody asked                                          | noSeedFetchWhenOffRetractedOrBlocked |
// | a seed want, the post never on screen; then the screen moves on | author (slot busy) | kept and fetched                     | aSeedWantIsNotDroppedWhenItsPostIsOffScreen |
// | a visible-only want, then the screen moves on  | author (slot busy)    | dropped, never asked                                  | aSeedWantIsNotDroppedWhenItsPostIsOffScreen |
// | seeded, then on screen, then off               | author (slot busy)    | kept (it is still a seed)                             | aSeedWantIsNotDroppedWhenItsPostIsOffScreen |
// | on screen, then seeded, then off               | author (slot busy)    | kept                                                  | aSeedWantIsNotDroppedWhenItsPostIsOffScreen |
// | three seed wants wait; a post comes on screen; a photo is opened; a seeded post comes on screen | author (slot busy) | asked: opened, visible, the seeded one now visible, then the other seeds in order | visibleAndOpenedGoAheadOfQueuedSeeds |
// | seeded while the thumbnails of the same pull are still being stored (a photo without screen) | author | nothing asked: the thumbnail came with the pull | aSeedWaitsForThumbnailsBeingStored |
//
// SERVING (someone asks my phone)
// | Requester            | Record                          | expected                         | test |
// |----------------------|---------------------------------|----------------------------------|------|
// | a member             | group post I hold               | the bytes                        | aMemberIsServed |
// | not a member         | group post I hold (I am not its author) | refused, as "not held"   | aStrangerIsRefusedByANonAuthorHolder |
// | a member             | a blob I do not hold            | refused, the same way            | aStrangerIsRefusedByANonAuthorHolder |
// | unidentified         | public-log post / open-group post | the bytes                      | anUnidentifiedRequesterGetsPublicPhotosOnly |
// | unidentified         | group post / two-person post    | refused                          | anUnidentifiedRequesterGetsPublicPhotosOnly |
// | anyone               | open-group post by a banned author | refused                       | anUnidentifiedRequesterGetsPublicPhotosOnly |
// | a member             | post its author retracted       | refused at once; file deleted once I am told | aRetractedPostsBlobIsRefusedAndDeleted |
// | a member             | live post sharing a retracted post's blob | the bytes; refused under the retracted post's id | aBlobSharedWithALivePostSurvivesTheOthersRetract |
// | a member             | post by an author I blocked     | refused; nothing deleted; served again after unblock | aBlockedAuthorsBlobIsNotServed |
// | 5 at the same moment | public post                     | 4 served, the 5th busy; served once a slot frees | theFifthSimultaneousRequestIsBusy |
// | a member             | a held blob under another post's id, an unknown id, a roster's id | refused | aBlobNotNamedByItsRecordIsRefused |
//
// NOT MODELLED (a pass here says nothing about these): transfer time (the fabric moves bytes at
// once, so progress is one step and "at once" counts providers, not transfers on the wire); a
// transfer failing part-way; the live runtime's own limit on sends; the app going to the
// background (the hold itself is the app target's code and is not tested).
// n/a: bytes longer than the signed size with the right hash (impossible: the hash fixes the bytes).

typealias TestBlobProvider = @Sendable (BlobID, RecordID, IdentityHash?) async -> BlobAnswer

/// A door that holds callers until it is opened.
final class BlobGate: Sendable {
    private let isOpen = LockIsolated(false)
    let waiting = LockIsolated(0)

    func pass() async {
        waiting.withValue { $0 += 1 }
        while !isOpen.value { try? await Task.sleep(for: .milliseconds(2)) }
        waiting.withValue { $0 -= 1 }
    }

    func open() { isOpen.setValue(true) }
}

@MainActor
@Suite struct MediaFeatureTests {
    let fabric = InMemoryFabric()
    let me = Signer.ephemeral()
    let owner = Signer.ephemeral()
    let bea = Signer.ephemeral()
    let cal = Signer.ephemeral()
    let stranger = Signer.ephemeral()
    let circle: CircleID
    let nonce: CircleNonce
    let recordStore: RecordStore
    let blobStore = BlobStore.inMemory()
    let blocked = BlockedPeople()
    let clock = TestClock()
    let provider = LockIsolated<TestBlobProvider?>(nil)
    let delegates = LockIsolated<[MediaFeature.Action.Delegate]>([])
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let nowMs: UInt64 = 1_800_000_000_000

    init() throws {
        recordStore = try RecordStore.inMemory()
        (circle, nonce) = CircleID.mint(owner: owner.identity)
    }

    var group: SocialKernel.Scope { .circle(circle) }

    func makeStore(limits: MediaLimits = .standard, blobs: BlobStore? = nil,
                   mesh adjust: (inout MeshClient) -> Void = { _ in }) -> TestStoreOf<MediaFeature> {
        var mesh = fabric.register(me.identity)
        let base = mesh.serveBlobs
        mesh.serveBlobs = { [provider] installed in
            provider.setValue(installed)
            await base(installed)
        }
        adjust(&mesh)
        let client = mesh
        let now = Self.now
        let store = TestStore(initialState: MediaFeature.State()) {
            CombineReducers {
                MediaFeature()
                Reduce<MediaFeature.State, MediaFeature.Action> { [delegates] _, action in
                    if case let .delegate(delegate) = action { delegates.withValue { $0.append(delegate) } }
                    return .none
                }
            }
        } withDependencies: { [recordStore, blobStore, blocked, clock, me] in
            $0.meshClient = client
            $0.recordStore = recordStore
            $0.blobStore = blobs ?? blobStore
            $0.blockedPeople = blocked
            $0.signer = me
            $0.mediaLimits = limits
            $0.continuousClock = clock
            $0.date.now = now
        }
        store.exhaustivity = .off
        return store
    }

    /// Loads what is held and registers the serve provider.
    func start(_ store: TestStoreOf<MediaFeature>) async {
        await store.send(.start)
        await store.receive(\.heldLoaded)
        #expect(await waitUntil { provider.value != nil })
    }

    @discardableResult
    func seed(_ record: RecordEnvelope) async throws -> RecordEnvelope {
        _ = try await recordStore.append(record, 1)
        return record
    }

    func seedGroup() async throws {
        try await seed(rosterEnvelope(owner, circle, [owner, me, bea, cal], nonce: nonce))
    }

    /// Puts every tier of `photo` in my blob store for `post`.
    func hold(_ photo: TestPhoto, for post: RecordEnvelope, tiers: [String]? = nil, mine: Bool = false) async throws {
        for (name, data) in photo.bytes where tiers?.contains(name) ?? true {
            _ = try await blobStore.put(data, name, post.id, post.author, mine)
        }
    }

    /// Another phone on the fabric: it serves every tier of `photos`, refuses anything else, or
    /// always says `answer`; `gate` holds each request until opened.
    @discardableResult
    func peer(_ signer: Signer, holding photos: [TestPhoto] = [], always answer: BlobAnswer? = nil,
              gate: BlobGate? = nil) async -> MeshClient {
        let client = fabric.register(signer.identity)
        var table: [BlobID: Data] = [:]
        for photo in photos {
            for (name, data) in photo.bytes { table[photo.hash(name)] = data }
        }
        let held = table
        await client.serveBlobs { blob, _, _ in
            await gate?.pass()
            if let answer { return answer }
            return held[blob].map(BlobAnswer.bytes) ?? .refused
        }
        return client
    }

    /// The phones I asked for `blob`, in order.
    func asked(_ blob: BlobID) -> [IdentityHash] {
        fabric.blobServersAsked(by: me.identity, for: blob)
    }

    /// What `client` gets when it asks my phone: the bytes, or the error.
    func ask(_ client: MeshClient, _ blob: BlobID, _ record: RecordID) async -> Result<Data, BlobFetchError> {
        do {
            return .success(try await client.fetchBlob(blob, record, me.identity, 1_000_000) { _, _ in })
        } catch let error as BlobFetchError {
            return .failure(error)
        } catch {
            Issue.record("unexpected error \(error)")
            return .failure(.notHeld)
        }
    }

    /// Waits until the store's state, with every action received so far applied, satisfies
    /// `condition`. (A non-exhaustive `TestStore` only moves its state on when asked.)
    func reach(_ store: TestStoreOf<MediaFeature>, timeout: Duration = .seconds(2), _ condition: () -> Bool) async -> Bool {
        let real = ContinuousClock()
        let deadline = real.now.advanced(by: timeout)
        while true {
            await store.skipReceivedActions(strict: false)
            if condition() { return true }
            if real.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    /// Every effect has ended and the state has caught up.
    func done(_ store: TestStoreOf<MediaFeature>) async {
        await store.finish()
        await store.skipReceivedActions(strict: false)
    }

    /// A short real wait in which nothing should happen.
    func quiet() async {
        try? await Task.sleep(for: .milliseconds(60))
    }

    // MARK: - Fetching

    @Test func aStoredPostFetchesItsThumb() async throws {
        try await seedGroup()
        let (a, b) = (TestPhoto(seed: 1), TestPhoto(seed: 2))
        let post = try await seed(photoPost([a, b], by: owner, scope: group))
        await peer(owner, holding: [a, b])
        let store = makeStore()

        await store.send(.postStored(post.id, from: owner.identity))
        let thumbs: Set<BlobID> = [a.hash("thumb"), b.hash("thumb")]
        #expect(await reach(store) { store.state.held == thumbs })
        #expect(store.state.fetching.isEmpty)
        #expect(store.state.failed.isEmpty)
        #expect(await blobStore.data(a.hash("thumb")) == a.data("thumb"))
        #expect(await blobStore.data(b.hash("thumb")) == b.data("thumb"))
        #expect(await blobStore.refs(b.hash("thumb")) == [post.id])
        let rows = await blobStore.rows()
        #expect(rows.map(\.tier) == ["thumb", "thumb"])
        #expect(rows.allSatisfy { !$0.mine && $0.author == owner.identity && $0.lastShown == Self.nowMs })
        // Cost: two requests, both to the author about this post, nothing above a thumbnail.
        #expect(fabric.blobRequests.count == 2)
        #expect(Set(fabric.blobRequests.map(\.blob)) == thumbs)
        #expect(fabric.blobRequests.allSatisfy { $0.record == post.id && $0.server == owner.identity })
        #expect(fabric.blobBytes(to: me.identity) == 400)
        await done(store)
    }

    @Test func aThumbThatCameWithThePullIsNotFetchedAgain() async throws {
        try await seedGroup()
        let (a, b) = (TestPhoto(seed: 1), TestPhoto(seed: 2))
        let post = try await seed(photoPost([a, b], by: owner, scope: group))
        await peer(owner, holding: [a, b])
        let store = makeStore()

        // As the sync layer reports a pulled post: the blobs of the reply, then the post.
        let stray = Data(repeating: 9, count: 50)
        await store.send(.thumbsArrived([a.data("thumb"), stray]))
        await store.send(.postStored(post.id, from: owner.identity))
        #expect(await reach(store) { store.state.held == [a.hash("thumb"), b.hash("thumb")] })
        await done(store)
        #expect(asked(a.hash("thumb")).isEmpty, "the thumbnail that came with the pull is not asked for")
        #expect(asked(b.hash("thumb")) == [owner.identity])
        #expect(await blobStore.held() == [a.hash("thumb"), b.hash("thumb")], "the stray blob was dropped")
        #expect(await blobStore.refs(a.hash("thumb")) == [post.id])
    }

    @Test func visibleFetchesScreenAndNeverFull() async throws {
        try await seedGroup()
        let a = TestPhoto(seed: 1)
        let post = try await seed(photoPost([a], by: owner, scope: group))
        try await hold(a, for: post, tiers: ["thumb"])
        await peer(owner, holding: [a])
        let store = makeStore()
        await start(store)

        await store.send(.postsVisible([post.id]))
        #expect(await reach(store) { store.state.held == [a.hash("thumb"), a.hash("screen")] })
        await done(store)
        #expect(await blobStore.data(a.hash("screen")) == a.data("screen"))
        #expect(fabric.blobRequests.map(\.blob) == [a.hash("screen")])
        #expect(asked(a.hash("full")).isEmpty)
        // Shown again: nothing more is asked.
        await store.send(.postsVisible([post.id]))
        await done(store)
        #expect(fabric.blobRequests.count == 1)
    }

    @Test func openingFetchesFull() async throws {
        try await seedGroup()
        let (a, b) = (TestPhoto(seed: 1), TestPhoto(seed: 2))
        let post = try await seed(photoPost([a, b], by: owner, scope: group))
        await peer(owner, holding: [a, b])
        let store = makeStore()
        await start(store)

        await store.send(.photoOpened(post.id, index: 1))
        #expect(await reach(store) { store.state.held == [b.hash("full")] })
        await done(store)
        #expect(await blobStore.data(b.hash("full")) == b.data("full"))
        #expect(fabric.blobRequests.map(\.blob) == [b.hash("full")], "only the opened photo, only its full size")
        // An index the post does not have asks for nothing.
        await store.send(.photoOpened(post.id, index: 2))
        await done(store)
        #expect(fabric.blobRequests.count == 1)
    }

    @Test func aPostWithOnlyOneTierUsesIt() async throws {
        try await seedGroup()
        let tiny = TestPhoto(seed: 1, tiers: [("thumb", 150)])
        let medium = TestPhoto(seed: 2, tiers: [("thumb", 150), ("screen", 900)])
        let post = try await seed(photoPost([tiny, medium], by: owner, scope: group))
        await peer(owner, holding: [tiny, medium])
        let store = makeStore()
        await start(store)

        // On screen: the tiny photo's only tier, the medium one's screen.
        await store.send(.postsVisible([post.id]))
        #expect(await reach(store) { store.state.held == [tiny.hash("thumb"), medium.hash("screen")] })
        // Opened: the tiny one has nothing larger (already held, nothing asked); the medium one's
        // largest is the screen it already has.
        await store.send(.photoOpened(post.id, index: 0))
        await store.send(.photoOpened(post.id, index: 1))
        await done(store)
        #expect(store.state.held == [tiny.hash("thumb"), medium.hash("screen")])
        #expect(Set(fabric.blobRequests.map(\.blob)) == [tiny.hash("thumb"), medium.hash("screen")])
        #expect(fabric.blobRequests.count == 2, "each exactly once")
    }

    @Test func aTierSignedAboveItsCapIsNeverFetched() async throws {
        try await seedGroup()
        var limits = MediaLimits.standard
        limits.full.maxBytes = 4_999   // the photo's `full` is 5,000 bytes: one over
        let a = TestPhoto(seed: 1)
        let post = try await seed(photoPost([a], by: owner, scope: group))
        await peer(owner, holding: [a])
        let store = makeStore(limits: limits)
        await start(store)

        await store.send(.photoOpened(post.id, index: 0))
        #expect(await reach(store) { store.state.held == [a.hash("screen")] })
        await done(store)
        #expect(asked(a.hash("full")).isEmpty)

        // Exactly at the cap it is fetched.
        limits.full.maxBytes = 5_000
        let b = TestPhoto(seed: 2)
        let second = try await seed(photoPost([b], by: owner, scope: group, at: 1_800_000_000_005))
        await peer(owner, holding: [a, b])
        let atCap = makeStore(limits: limits)
        await start(atCap)
        await atCap.send(.photoOpened(second.id, index: 0))
        #expect(await reach(atCap) { atCap.state.held.contains(b.hash("full")) })
        await done(atCap)
    }

    @Test func candidatesAreTriedInOrder() async throws {
        try await seedGroup()
        var limits = MediaLimits.standard
        limits.authorFirstUpTo = 4   // the group has exactly 4 readers: the author goes first
        let a = TestPhoto(seed: 1)
        let post = try await seed(photoPost([a], by: owner, scope: group))
        await peer(owner)
        await peer(bea)
        await peer(cal)
        let store = makeStore(limits: limits)

        // Nobody has it: author, then the peer the post came from, then the one other reader.
        await store.send(.postStored(post.id, from: bea.identity))
        #expect(await reach(store) { store.state.failed == [a.hash("thumb")] })
        #expect(asked(a.hash("thumb")) == [owner.identity, bea.identity, cal.identity])
        await done(store)

        // The source holds a second photo: the walk stops there.
        let b = TestPhoto(seed: 2)
        let second = try await seed(photoPost([b], by: owner, scope: group, at: 1_800_000_000_005))
        await peer(bea, holding: [b])
        await store.send(.postStored(second.id, from: bea.identity))
        #expect(await reach(store) { store.state.held == [b.hash("thumb")] })
        #expect(asked(b.hash("thumb")) == [owner.identity, bea.identity])
        await done(store)
    }

    @Test func inALargeScopeTheSourceIsAskedFirstAndTheAuthorLast() async throws {
        try await seedGroup()
        var limits = MediaLimits.standard
        limits.authorFirstUpTo = 3   // 4 readers is one above
        let a = TestPhoto(seed: 1)
        let post = try await seed(photoPost([a], by: owner, scope: group))
        await peer(owner, holding: [a])
        await peer(bea)
        await peer(cal)
        let store = makeStore(limits: limits)

        await store.send(.postStored(post.id, from: bea.identity))
        #expect(await reach(store) { store.state.held == [a.hash("thumb")] })
        #expect(asked(a.hash("thumb")) == [bea.identity, cal.identity, owner.identity])
        await done(store)
    }

    @Test func busyMovesOn() async throws {
        try await seedGroup()
        let a = TestPhoto(seed: 1)
        let post = try await seed(photoPost([a], by: owner, scope: group))
        await peer(owner, always: .busy)
        await peer(bea, holding: [a])
        await peer(cal)
        let store = makeStore()

        await store.send(.postStored(post.id, from: bea.identity))
        #expect(await reach(store) { store.state.held == [a.hash("thumb")] })
        #expect(asked(a.hash("thumb")) == [owner.identity, bea.identity])
        #expect(fabric.blobTransfers(from: owner.identity) == 0)
        await done(store)
    }

    @Test func everyoneBusyIsAskedAgainThreeTimesThenFails() async throws {
        try await seedGroup()
        let a = TestPhoto(seed: 1)
        let blob = a.hash("thumb")
        let post = try await seed(photoPost([a], by: owner, scope: group))
        await peer(owner, always: .busy)
        await peer(bea)
        await peer(cal)
        let store = makeStore()

        await store.send(.postStored(post.id, from: owner.identity))
        #expect(await reach(store) { store.state.wants[blob]?.rounds == 1 })
        // Waiting, outside the fetch slots, not yet failed. (The two others come in hash order.)
        #expect(asked(blob).first == owner.identity)
        #expect(asked(blob).sorted() == [owner.identity, bea.identity, cal.identity].sorted())
        #expect(store.state.fetching.isEmpty)
        #expect(store.state.failed.isEmpty)
        // Not before the first wait is over.
        await clock.advance(by: .seconds(1))
        await quiet()
        #expect(asked(blob).count == 3)

        for _ in 0..<60 where !store.state.failed.contains(blob) {
            await clock.advance(by: .seconds(1))
            _ = await reach(store, timeout: .milliseconds(40)) { store.state.failed.contains(blob) }
        }
        #expect(store.state.failed == [blob])
        // Cost: the first walk and one per backoff, never more.
        #expect(asked(blob).filter { $0 == owner.identity }.count == 1 + MediaFeature.busyBackoffs.count)
        #expect(asked(blob).count == 3 * (1 + MediaFeature.busyBackoffs.count))
        await clock.advance(by: .seconds(120))
        await quiet()
        #expect(asked(blob).count == 3 * (1 + MediaFeature.busyBackoffs.count), "and then it stops")
    }

    @Test func wrongBytesMoveOnAndNothingIsStored() async throws {
        try await seedGroup()
        let a = TestPhoto(seed: 1)
        let post = try await seed(photoPost([a], by: owner, scope: group))
        await peer(owner, holding: [a])
        await peer(bea, holding: [a])
        await peer(cal, holding: [a])
        // A mesh that hands back bytes of the right length that are not the photo, from `liars`.
        let liars = LockIsolated<Set<IdentityHash>>([owner.identity])
        let lies = LockIsolated(0)
        let store = makeStore { mesh in
            let base = mesh.fetchBlob
            mesh.fetchBlob = { blob, record, peer, maxBytes, progress in
                guard liars.value.contains(peer) else { return try await base(blob, record, peer, maxBytes, progress) }
                lies.withValue { $0 += 1 }
                return Data(repeating: 0xEE, count: maxBytes)
            }
        }

        // The author lies, the source is honest.
        await store.send(.postStored(post.id, from: bea.identity))
        #expect(await reach(store) { store.state.held == [a.hash("thumb")] })
        await done(store)
        #expect(lies.value == 1)
        #expect(await blobStore.data(a.hash("thumb")) == a.data("thumb"))
        #expect(await blobStore.rows().count == 1)

        // Everyone lies: nothing is stored, nothing is shown.
        liars.setValue([owner.identity, bea.identity, cal.identity])
        let b = TestPhoto(seed: 2)
        let second = try await seed(photoPost([b], by: owner, scope: group, at: 1_800_000_000_005))
        await store.send(.postStored(second.id, from: bea.identity))
        #expect(await reach(store) { store.state.failed == [b.hash("thumb")] })
        await done(store)
        #expect(lies.value == 4)
        #expect(await blobStore.rows().count == 1)
        #expect(await blobStore.data(b.hash("thumb")) == nil)
        #expect(!store.state.held.contains(b.hash("thumb")))

        // The fabric's own corrupt switch (the mesh reports a hash mismatch): passed over the same way.
        liars.setValue([])
        fabric.corruptBlobs(from: owner.identity)
        let c = TestPhoto(seed: 3)
        let third = try await seed(photoPost([c], by: owner, scope: group, at: 1_800_000_000_006))
        await peer(bea, holding: [c])
        await peer(owner, holding: [c])
        await store.send(.postStored(third.id, from: bea.identity))
        #expect(await reach(store) { store.state.held.contains(c.hash("thumb")) })
        #expect(asked(c.hash("thumb")) == [owner.identity, bea.identity])
        #expect(await blobStore.data(c.hash("thumb")) == c.data("thumb"))
        await done(store)
    }

    @Test func allCandidatesFailingMarksItFailed() async throws {
        try await seedGroup()
        let a = TestPhoto(seed: 1)
        let post = try await seed(photoPost([a], by: owner, scope: group))
        await peer(owner)
        await peer(bea)
        await peer(cal)
        let store = makeStore()

        await store.send(.postStored(post.id, from: bea.identity))
        await done(store)
        #expect(store.state.failed == [a.hash("thumb")])
        #expect(store.state.fetching.isEmpty)
        #expect(store.state.held.isEmpty)
        #expect(await blobStore.held().isEmpty)
        // Cost: each candidate once, and no timer left running.
        #expect(asked(a.hash("thumb")).sorted() == [owner.identity, bea.identity, cal.identity].sorted())
        await clock.advance(by: .seconds(120))
        await quiet()
        #expect(asked(a.hash("thumb")).count == 3)
        // Seen again on screen: a failed photo is not hammered.
        await store.send(.postStored(post.id, from: bea.identity))
        await done(store)
        #expect(asked(a.hash("thumb")).count == 3)
    }

    @Test func aFailedBlobRetriesWhenItsCandidateBecomesReachable() async throws {
        try await seedGroup()
        let a = TestPhoto(seed: 1)
        let blob = a.hash("thumb")
        let post = try await seed(photoPost([a], by: owner, scope: group))
        await peer(owner)
        await peer(bea, holding: [a])
        await peer(cal)
        fabric.setOnline(bea.identity, false)
        let store = makeStore()

        // The one holder has no path: it is skipped, the others refuse.
        await store.send(.postStored(post.id, from: bea.identity))
        #expect(await reach(store) { store.state.failed == [blob] })
        #expect(asked(blob) == [owner.identity, cal.identity])

        // Someone who was never a candidate turns up: nothing is asked.
        await store.send(.peerReachable(stranger.identity))
        await done(store)
        #expect(asked(blob).count == 2)
        #expect(store.state.failed == [blob])

        // The holder turns up.
        fabric.setOnline(bea.identity, true)
        await store.send(.peerReachable(bea.identity))
        #expect(await reach(store) { store.state.held == [blob] })
        await done(store)
        #expect(store.state.failed.isEmpty)
        #expect(asked(blob) == [owner.identity, cal.identity, owner.identity, bea.identity])
        // Reachable again later: it is held, nothing more is asked.
        await store.send(.peerReachable(bea.identity))
        await done(store)
        #expect(asked(blob).count == 4)
    }

    @Test func transportOnlineRetriesEveryFailedBlob() async throws {
        try await seedGroup()
        let (a, b) = (TestPhoto(seed: 1), TestPhoto(seed: 2))
        let post = try await seed(photoPost([a, b], by: owner, scope: group))
        await peer(owner)
        await peer(bea)
        await peer(cal)
        let store = makeStore()
        await store.send(.postStored(post.id, from: owner.identity))
        #expect(await reach(store) { store.state.failed == [a.hash("thumb"), b.hash("thumb")] })
        await done(store)

        await peer(owner, holding: [a, b])
        await store.send(.transportOnline)
        #expect(await reach(store) { store.state.held == [a.hash("thumb"), b.hash("thumb")] })
        #expect(store.state.failed.isEmpty)
        await done(store)
    }

    @Test func aTapRetriesOne() async throws {
        try await seedGroup()
        let (a, b) = (TestPhoto(seed: 1), TestPhoto(seed: 2))
        let post = try await seed(photoPost([a, b], by: owner, scope: group))
        await peer(owner)
        await peer(bea)
        await peer(cal)
        let store = makeStore()
        await store.send(.postStored(post.id, from: owner.identity))
        #expect(await reach(store) { store.state.failed == [a.hash("thumb"), b.hash("thumb")] })
        await done(store)

        await peer(owner, holding: [a, b])
        await store.send(.retryTapped(a.hash("thumb")))
        #expect(await reach(store) { store.state.held == [a.hash("thumb")] })
        await done(store)
        #expect(store.state.failed == [b.hash("thumb")], "the other one was not tapped")
        #expect(asked(b.hash("thumb")).count == 3)
    }

    @Test(arguments: [4, 5, 6])
    func noMoreThanFourFetchesAtOnce(photos count: Int) async throws {
        try await seedGroup()
        let photos = (0..<count).map { TestPhoto(seed: UInt8($0 + 1)) }
        let post = try await seed(photoPost(photos, by: owner, scope: group))
        let gate = BlobGate()
        await peer(owner, holding: photos, gate: gate)
        let store = makeStore()

        await store.send(.postStored(post.id, from: owner.identity))
        #expect(await waitUntil { fabric.blobRequests.count == 4 })
        await quiet()
        #expect(fabric.blobRequests.count == 4, "the rest wait for a slot")
        #expect(await reach(store) { store.state.fetching.count == 4 })
        gate.open()
        #expect(await reach(store) { store.state.held.count == count })
        await done(store)
        #expect(fabric.peakBlobServing(owner.identity) == 4)
        #expect(fabric.blobRequests.count == count, "each exactly once")
    }

    @Test func scrollingAwayDropsWhatStillWaited() async throws {
        try await seedGroup()
        var limits = MediaLimits.standard
        limits.maxServing = 1
        let photos = (0..<3).map { TestPhoto(seed: UInt8($0 + 1)) }
        var posts: [RecordEnvelope] = []
        for (index, photo) in photos.enumerated() {
            posts.append(try await seed(photoPost([photo], by: owner, scope: group, at: 1_800_000_000_000 + UInt64(index))))
        }
        let gate = BlobGate()
        await peer(owner, holding: photos, gate: gate)
        let store = makeStore(limits: limits)
        await start(store)

        await store.send(.postsVisible(posts.map(\.id)))
        #expect(await waitUntil { fabric.blobRequests.count == 1 })
        // The first is on its way; the other two wait. Now only the third is on screen.
        await store.send(.postsVisible([posts[2].id]))
        gate.open()
        #expect(await reach(store) { store.state.held == [photos[0].hash("screen"), photos[2].hash("screen")] })
        await done(store)
        #expect(asked(photos[1].hash("screen")).isEmpty)
        #expect(fabric.blobRequests.count == 2)
    }

    @Test(arguments: [(3_999, true), (4_000, false)])
    func overBudgetEvictsAfterAPut(budget: Int, evicts: Bool) async throws {
        try await seedGroup()
        var limits = MediaLimits.standard
        limits.cacheBudgetBytes = budget
        // Held already: bea's old screen (2,000 bytes, never shown) and my own full size (5,000).
        let old = TestPhoto(seed: 1)
        let oldPost = try await seed(photoPost([old], by: bea, scope: group, at: 1_800_000_000_001))
        try await hold(old, for: oldPost, tiers: ["screen"])
        let own = TestPhoto(seed: 2)
        let ownPost = try await seed(photoPost([own], by: me, scope: group, at: 1_800_000_000_002))
        try await hold(own, for: ownPost, tiers: ["full"], mine: true)
        // Arriving: the owner's screen (2,000 bytes). Other people's bytes become 4,000.
        let new = TestPhoto(seed: 3)
        let newPost = try await seed(photoPost([new], by: owner, scope: group, at: 1_800_000_000_003))
        await peer(owner, holding: [new])
        let store = makeStore(limits: limits)
        await start(store)

        await store.send(.postsVisible([newPost.id]))
        #expect(await reach(store) { store.state.held.contains(new.hash("screen")) })
        await done(store)
        var expected: Set<BlobID> = [new.hash("screen"), own.hash("full")]
        if !evicts { expected.insert(old.hash("screen")) }
        #expect(await blobStore.held() == expected)
        #expect(store.state.held == expected)
    }

    @Test func showingAHeldPhotoMarksItShownOncePerMinute() async throws {
        try await seedGroup()
        let a = TestPhoto(seed: 1)
        let post = try await seed(photoPost([a], by: owner, scope: group))
        try await hold(a, for: post, tiers: ["thumb", "screen"])
        let touches = LockIsolated<[BlobID]>([])
        var counting = blobStore
        let base = blobStore
        counting.touch = { id, now in
            touches.withValue { $0.append(id) }
            await base.touch(id, now)
        }
        let store = makeStore(blobs: counting)
        await start(store)

        await store.send(.postsVisible([post.id]))
        await done(store)
        #expect(touches.value == [a.hash("screen")])
        #expect(await blobStore.rows().first { $0.id == a.hash("screen") }?.lastShown == Self.nowMs)
        // Still on screen, again and again within the minute: one mark is enough.
        await store.send(.postsVisible([post.id]))
        await store.send(.postsVisible([post.id]))
        await done(store)
        #expect(touches.value.count == 1)
        #expect(fabric.blobRequests.isEmpty)
    }

    @Test func myOwnPostAsksForTheHold() async throws {
        try await seedGroup()
        let a = TestPhoto(seed: 1)
        let mine = try await seed(photoPost([a], by: me, scope: group))
        try await hold(a, for: mine, mine: true)   // the composer stored every tier before publishing
        await peer(owner)
        let store = makeStore()

        await store.send(.postStored(mine.id, from: nil))
        #expect(await waitUntil { delegates.value == [.holdForPhotoPost] })
        await done(store)
        #expect(store.state.held == [a.hash("thumb"), a.hash("screen"), a.hash("full")])
        #expect(fabric.blobRequests.isEmpty, "my own photos are never fetched")

        // Someone else's post with no known source, and a post with no photos: no hold.
        let b = TestPhoto(seed: 2)
        let theirs = try await seed(photoPost([b], by: owner, scope: group, at: 1_800_000_000_005))
        let words = try #require(RecordEnvelope(try me.sign(PostBody(text: "words"), kind: .post, scope: group,
                                                            issuedAt: 1_800_000_000_006)))
        try await seed(words)
        await store.send(.postStored(theirs.id, from: nil))
        await store.send(.postStored(words.id, from: nil))
        await done(store)
        #expect(delegates.value == [.holdForPhotoPost])
    }

    @Test func blockingDropsWhatWasStillWanted() async throws {
        try await seedGroup()
        let (a, b) = (TestPhoto(seed: 1), TestPhoto(seed: 2))
        let ownersPost = try await seed(photoPost([a], by: owner, scope: group))
        let beasPost = try await seed(photoPost([b], by: bea, scope: group, at: 1_800_000_000_005))
        await peer(owner)
        await peer(bea)
        await peer(cal)
        let store = makeStore()
        await store.send(.postStored(ownersPost.id, from: cal.identity))
        await store.send(.postStored(beasPost.id, from: cal.identity))
        #expect(await reach(store) { store.state.failed == [a.hash("thumb"), b.hash("thumb")] })
        await done(store)

        blocked.set([owner.identity])
        await store.send(.blocked(owner.identity))
        #expect(store.state.failed == [b.hash("thumb")])
        let before = asked(a.hash("thumb")).count
        let earlier = asked(b.hash("thumb")).count
        await store.send(.transportOnline)
        #expect(await waitUntil { asked(b.hash("thumb")).count == earlier + 2 })
        await done(store)
        #expect(asked(a.hash("thumb")).count == before, "the blocked author's photo is not asked for again")
        #expect(asked(b.hash("thumb")).suffix(2).sorted() == [bea.identity, cal.identity].sorted(),
                "and a blocked person is not asked for anything")
    }

    // MARK: - Seeding

    @Test func aSeededPostFetchesTheScreenSizeOfEachPhoto() async throws {
        try await seedGroup()
        var limits = MediaLimits.standard
        limits.authorFirstUpTo = 3   // 4 readers: a large scope, where the author would go last
        let a = TestPhoto(seed: 1)
        let small = TestPhoto(seed: 2, tiers: [("thumb", 150)])
        let shared = TestPhoto(seed: 3)
        let earlier = try await seed(photoPost([shared], by: owner, scope: group, at: 1_800_000_000_001))
        try await hold(shared, for: earlier, tiers: ["thumb", "screen"])
        let post = try await seed(photoPost([a, small, shared], by: owner, scope: group, at: 1_800_000_000_002))
        try await hold(small, for: post)
        await peer(owner, holding: [a, small, shared])
        await peer(bea)
        await peer(cal)
        let store = makeStore(limits: limits)
        await start(store)

        await store.send(.postSeeded(post.id))
        #expect(await reach(store) { store.state.held.contains(a.hash("screen")) })
        await done(store)
        // The author is the source: asked first, and only her.
        #expect(fabric.blobRequests.map(\.blob) == [a.hash("screen")])
        #expect(asked(a.hash("screen")) == [owner.identity])
        #expect(asked(a.hash("full")).isEmpty)
        #expect(await blobStore.refs(a.hash("screen")) == [post.id])
        // What was held is referenced for this post too, without asking anyone.
        #expect(await blobStore.refs(shared.hash("screen")) == [earlier.id, post.id])
        #expect(await blobStore.refs(small.hash("thumb")) == [post.id])
        #expect(store.state.wants.isEmpty)
    }

    @Test func noSeedFetchWhenOffRetractedOrBlocked() async throws {
        try await seedGroup()
        let photos = (0..<4).map { TestPhoto(seed: UInt8($0 + 1)) }
        var posts: [RecordEnvelope] = []
        for (index, photo) in photos.enumerated() {
            posts.append(try await seed(photoPost([photo], by: owner, scope: group, at: 1_800_000_000_000 + UInt64(index))))
        }
        await peer(owner, holding: photos)
        await peer(bea)
        await peer(cal)

        // Off.
        var off = MediaLimits.standard
        off.seedFetch = false
        let quiet = makeStore(limits: off)
        await start(quiet)
        await quiet.send(.postSeeded(posts[0].id))
        await done(quiet)
        #expect(fabric.blobRequests.isEmpty, "seedFetch off")

        let store = makeStore()
        await start(store)
        // Reported retracted.
        await store.send(.retracted(posts[1].id))
        await store.send(.postSeeded(posts[1].id))
        await done(store)
        #expect(fabric.blobRequests.isEmpty, "a retracted post")
        // Retracted in the store, not yet reported.
        try await seed(retractRecord(of: posts[2], by: owner))
        await store.send(.postSeeded(posts[2].id))
        await done(store)
        #expect(fabric.blobRequests.isEmpty, "a retract in the store")
        // Its author blocked: the other readers would be asked; nobody is.
        blocked.set([owner.identity])
        await store.send(.postSeeded(posts[3].id))
        await done(store)
        #expect(fabric.blobRequests.isEmpty, "a blocked author")
        #expect(store.state.wants.isEmpty)
        // The control: the same post seeded with nothing in the way is fetched.
        blocked.set([])
        await store.send(.postSeeded(posts[3].id))
        #expect(await reach(store) { store.state.held.contains(photos[3].hash("screen")) })
        await done(store)
    }

    /// One fetch slot, taken by a photo whose holder is slow: everything else waits in the queue.
    func busySlot(_ store: TestStoreOf<MediaFeature>, _ occupier: RecordEnvelope) async {
        await store.send(.postsVisible([occupier.id]))
        #expect(await waitUntil { fabric.blobRequests.count == 1 })
        #expect(await reach(store) { store.state.fetching.count == 1 })
    }

    @Test func aSeedWantIsNotDroppedWhenItsPostIsOffScreen() async throws {
        try await seedGroup()
        var limits = MediaLimits.standard
        limits.maxServing = 1
        // o: the slow one in the slot; x: seeded only; y: on screen only; s: seeded, then on
        // screen; v: on screen, then seeded.
        let (o, x, y, s, v) = (TestPhoto(seed: 1), TestPhoto(seed: 2), TestPhoto(seed: 3), TestPhoto(seed: 4), TestPhoto(seed: 5))
        var posts: [RecordEnvelope] = []
        for (index, photo) in [o, x, y, s, v].enumerated() {
            posts.append(try await seed(photoPost([photo], by: owner, scope: group, at: 1_800_000_000_000 + UInt64(index))))
        }
        let gate = BlobGate()
        await peer(owner, holding: [o, x, y, s, v], gate: gate)
        let store = makeStore(limits: limits)
        await start(store)
        await busySlot(store, posts[0])

        // One at a time: each reads the store before it wants anything.
        await store.send(.postSeeded(posts[1].id))
        #expect(await reach(store) { store.state.queue == [x.hash("screen")] })
        await store.send(.postSeeded(posts[3].id))
        #expect(await reach(store) { store.state.queue == [x.hash("screen"), s.hash("screen")] })
        await store.send(.postsVisible([posts[0].id, posts[2].id, posts[3].id, posts[4].id]))
        #expect(await reach(store) { store.state.queue.count == 4 })
        await store.send(.postSeeded(posts[4].id))
        #expect(await reach(store) { store.state.wants[v.hash("screen")]?.screen == false })
        // The screen moves on to the slow one alone.
        await store.send(.postsVisible([posts[0].id]))
        await done(store)
        #expect(Set(store.state.queue) == [x.hash("screen"), s.hash("screen"), v.hash("screen")])

        gate.open()
        #expect(await reach(store) {
            store.state.held.isSuperset(of: [x.hash("screen"), s.hash("screen"), v.hash("screen")])
        })
        await done(store)
        #expect(asked(y.hash("screen")).isEmpty, "the visible-only want went with the screen")
        #expect(fabric.blobRequests.count == 4)
    }

    @Test func visibleAndOpenedGoAheadOfQueuedSeeds() async throws {
        try await seedGroup()
        var limits = MediaLimits.standard
        limits.maxServing = 1
        let photos = (0..<6).map { TestPhoto(seed: UInt8($0 + 1)) }
        var posts: [RecordEnvelope] = []
        for (index, photo) in photos.enumerated() {
            posts.append(try await seed(photoPost([photo], by: owner, scope: group, at: 1_800_000_000_000 + UInt64(index))))
        }
        let (o, x1, x2, x3, y, z) = (photos[0], photos[1], photos[2], photos[3], photos[4], photos[5])
        let gate = BlobGate()
        await peer(owner, holding: photos, gate: gate)
        let store = makeStore(limits: limits)
        await start(store)
        await busySlot(store, posts[0])

        // One at a time: each reads the store before it wants anything.
        for index in 1...3 {
            await store.send(.postSeeded(posts[index].id))
            #expect(await reach(store) { store.state.queue.count == index })
        }
        #expect(store.state.queue == [x1, x2, x3].map { $0.hash("screen") })
        await store.send(.postsVisible([posts[0].id, posts[4].id]))
        #expect(await reach(store) { store.state.queue == [y, x1, x2, x3].map { $0.hash("screen") } })
        await store.send(.photoOpened(posts[5].id, index: 0))
        #expect(await reach(store) { store.state.queue == [z.hash("full")] + [y, x1, x2, x3].map { $0.hash("screen") } })
        // A seeded post comes on screen: it moves up behind the other visible one.
        await store.send(.postsVisible([posts[0].id, posts[4].id, posts[3].id]))
        #expect(await reach(store) { store.state.queue == [z.hash("full")] + [y, x3, x1, x2].map { $0.hash("screen") } })

        gate.open()
        #expect(await reach(store) { store.state.held.count == 6 })
        await done(store)
        #expect(fabric.blobRequests.map(\.blob) == [o.hash("screen"), z.hash("full")] + [y, x3, x1, x2].map { $0.hash("screen") })
    }

    @Test func aSeedWaitsForThumbnailsBeingStored() async throws {
        try await seedGroup()
        let t = TestPhoto(seed: 1, tiers: [("thumb", 150)])
        let post = try await seed(photoPost([t], by: owner, scope: group))
        await peer(owner, holding: [t])
        // A blob store whose puts wait at a gate: the pull's thumbnail is still being stored.
        let gate = BlobGate()
        var slow = blobStore
        let base = blobStore
        slow.put = { bytes, tier, record, author, mine in
            await gate.pass()
            return try await base.put(bytes, tier, record, author, mine)
        }
        let store = makeStore(blobs: slow)

        await store.send(.thumbsArrived([t.data("thumb")]))
        #expect(await waitUntil { gate.waiting.value == 1 })
        await store.send(.postStored(post.id, from: owner.identity))
        await store.send(.postSeeded(post.id))
        await quiet()
        #expect(fabric.blobRequests.isEmpty)
        gate.open()
        #expect(await reach(store) { store.state.held == [t.hash("thumb")] })
        await done(store)
        #expect(fabric.blobRequests.isEmpty, "the thumbnail came with the pull; neither wanted it again")
    }

    // MARK: - Serving

    @Test func aMemberIsServed() async throws {
        try await seedGroup()
        let a = TestPhoto(seed: 1)
        let post = try await seed(photoPost([a], by: owner, scope: group))
        try await hold(a, for: post)
        let store = makeStore()
        await start(store)
        let member = await peer(bea)

        #expect(await ask(member, a.hash("thumb"), post.id) == .success(a.data("thumb")))
        #expect(await ask(member, a.hash("full"), post.id) == .success(a.data("full")))
        #expect(fabric.blobTransfers(from: me.identity, to: bea.identity) == 2)
        await done(store)
    }

    @Test func aStrangerIsRefusedByANonAuthorHolder() async throws {
        try await seedGroup()
        let (a, b) = (TestPhoto(seed: 1), TestPhoto(seed: 2))
        let post = try await seed(photoPost([a], by: owner, scope: group))
        let other = try await seed(photoPost([b], by: owner, scope: group, at: 1_800_000_000_005))
        try await hold(a, for: post)
        let store = makeStore()
        await start(store)
        let outsider = await peer(stranger)
        let member = await peer(bea)

        // I hold it and am not its author; the stranger is not in the group.
        #expect(await ask(outsider, a.hash("thumb"), post.id) == .failure(.notHeld))
        // A member asking for a photo I do not hold gets exactly the same answer.
        #expect(await ask(member, b.hash("thumb"), other.id) == .failure(.notHeld))
        #expect(fabric.blobTransfers(from: me.identity) == 0)
        #expect(fabric.blobBytes(to: stranger.identity) == 0)
        // The same photo, a member: served.
        #expect(await ask(member, a.hash("thumb"), post.id) == .success(a.data("thumb")))
        await done(store)
    }

    @Test func anUnidentifiedRequesterGetsPublicPhotosOnly() async throws {
        try await seedGroup()
        let (openID, openNonce) = CircleID.mint(owner: owner.identity)
        try await seed(rosterEnvelope(owner, openID, [owner], kind: .open, nonce: openNonce))
        let photos = (0..<5).map { TestPhoto(seed: UInt8($0 + 1)) }
        let inPublicLog = try await seed(photoPost([photos[0]], by: owner, scope: .publicLog(owner.identity)))
        let inOpenGroup = try await seed(photoPost([photos[1]], by: bea, scope: .circle(openID)))
        let inGroup = try await seed(photoPost([photos[2]], by: owner, scope: group))
        let inDirect = try await seed(photoPost([photos[3]], by: owner, scope: .direct(owner.identity, me.identity)))
        let byBanned = try await seed(photoPost([photos[4]], by: cal, scope: .circle(openID)))
        try await seed(try #require(RecordEnvelope(try owner.sign(
            BanBody(circle: openID, member: cal.identity), kind: .ban, scope: .circle(openID),
            issuedAt: 1_800_000_000_500))))
        for (photo, post) in zip(photos, [inPublicLog, inOpenGroup, inGroup, inDirect, byBanned]) {
            try await hold(photo, for: post)
        }
        let store = makeStore()
        await start(store)
        let serve = try #require(provider.value)
        func answer(_ index: Int, _ post: RecordEnvelope, to requester: IdentityHash?) async -> BlobAnswer {
            await serve(photos[index].hash("thumb"), post.id, requester)
        }

        #expect(await answer(0, inPublicLog, to: nil) == .bytes(photos[0].data("thumb")))
        #expect(await answer(1, inOpenGroup, to: nil) == .bytes(photos[1].data("thumb")))
        #expect(await answer(2, inGroup, to: nil) == .refused)
        #expect(await answer(3, inDirect, to: nil) == .refused)
        // The same four, identified as someone entitled: all served.
        #expect(await answer(2, inGroup, to: cal.identity) == .bytes(photos[2].data("thumb")))
        #expect(await answer(3, inDirect, to: owner.identity) == .bytes(photos[3].data("thumb")))
        // A two-person scope's third party, identified: refused.
        #expect(await answer(3, inDirect, to: cal.identity) == .refused)
        // An open group's banned author: refused to everyone.
        #expect(await answer(4, byBanned, to: nil) == .refused)
        #expect(await answer(4, byBanned, to: owner.identity) == .refused)
        await done(store)
    }

    @Test func aRetractedPostsBlobIsRefusedAndDeleted() async throws {
        try await seedGroup()
        let a = TestPhoto(seed: 1)
        let post = try await seed(photoPost([a], by: owner, scope: group))
        try await hold(a, for: post, tiers: ["thumb"])
        await peer(owner, holding: [a])
        let store = makeStore()
        await start(store)
        let member = await peer(bea)
        #expect(await ask(member, a.hash("thumb"), post.id) == .success(a.data("thumb")))

        // The retract is in the store: refused from that moment, even before I am told.
        try await seed(retractRecord(of: post, by: owner))
        #expect(await ask(member, a.hash("thumb"), post.id) == .failure(.notHeld))
        #expect(await blobStore.held() == [a.hash("thumb")])

        await store.send(.retracted(post.id))
        #expect(await reach(store) { store.state.held.isEmpty })
        await done(store)
        #expect(await blobStore.held().isEmpty, "the file is gone")
        #expect(await ask(member, a.hash("thumb"), post.id) == .failure(.notHeld))
        // Still on someone's screen for a moment: nothing is fetched for a retracted post.
        await store.send(.postsVisible([post.id]))
        await store.send(.postStored(post.id, from: owner.identity))
        await done(store)
        #expect(fabric.blobServersAsked(by: me.identity, for: a.hash("screen")).isEmpty)
        #expect(fabric.blobServersAsked(by: me.identity, for: a.hash("thumb")).isEmpty)

        // Someone else's "retract" of a second post is not its author's: still served.
        let b = TestPhoto(seed: 2)
        let second = try await seed(photoPost([b], by: owner, scope: group, at: 1_800_000_000_005))
        try await hold(b, for: second, tiers: ["thumb"])
        try await seed(retractRecord(of: second, by: cal))
        #expect(await ask(member, b.hash("thumb"), second.id) == .success(b.data("thumb")))
    }

    @Test func aBlobSharedWithALivePostSurvivesTheOthersRetract() async throws {
        try await seedGroup()
        let a = TestPhoto(seed: 1)
        let first = try await seed(photoPost([a], text: "first", by: owner, scope: group, at: 1_800_000_000_001))
        try await hold(a, for: first, tiers: ["thumb"])
        let store = makeStore()
        await start(store)
        let member = await peer(bea)

        // A second post naming the same photo arrives: the blob is already here, so it is only
        // referenced for the new post, without asking anyone.
        let second = try await seed(photoPost([a], text: "second", by: owner, scope: group, at: 1_800_000_000_002))
        await store.send(.postStored(second.id, from: owner.identity))
        await done(store)
        #expect(await blobStore.refs(a.hash("thumb")) == [first.id, second.id])
        #expect(fabric.blobRequests.isEmpty)

        try await seed(retractRecord(of: first, by: owner))
        await store.send(.retracted(first.id))
        await done(store)
        #expect(await blobStore.held() == [a.hash("thumb")], "the live post still names it")
        #expect(store.state.held == [a.hash("thumb")])
        #expect(await ask(member, a.hash("thumb"), second.id) == .success(a.data("thumb")))
        #expect(await ask(member, a.hash("thumb"), first.id) == .failure(.notHeld))
    }

    @Test func aBlockedAuthorsBlobIsNotServed() async throws {
        try await seedGroup()
        let a = TestPhoto(seed: 1)
        let post = try await seed(photoPost([a], by: owner, scope: group))
        try await hold(a, for: post, tiers: ["thumb"])
        let store = makeStore()
        await start(store)
        let member = await peer(bea)

        blocked.set([owner.identity])
        await store.send(.blocked(owner.identity))
        #expect(await ask(member, a.hash("thumb"), post.id) == .failure(.notHeld))
        #expect(await blobStore.held() == [a.hash("thumb")], "blocking deletes nothing")
        #expect(store.state.held == [a.hash("thumb")])

        blocked.set([])
        #expect(await ask(member, a.hash("thumb"), post.id) == .success(a.data("thumb")))
        await done(store)
    }

    @Test func theFifthSimultaneousRequestIsBusy() async throws {
        let a = TestPhoto(seed: 1)
        let post = try await seed(photoPost([a], by: me, scope: .publicLog(me.identity)))
        try await hold(a, for: post, tiers: ["thumb"], mine: true)
        // A blob store whose reads wait at a gate, so requests pile up inside the provider.
        let gate = BlobGate()
        var slow = blobStore
        let base = blobStore
        slow.data = { id in
            await gate.pass()
            return await base.data(id)
        }
        let store = makeStore(blobs: slow)
        await start(store)
        var clients: [MeshClient] = []
        for _ in 0..<5 { clients.append(await peer(Signer.ephemeral())) }
        let (blob, record, server) = (a.hash("thumb"), post.id, me.identity)

        let first = clients.prefix(4).map { client in
            Task { try await client.fetchBlob(blob, record, server, 1_000) { _, _ in } }
        }
        #expect(await waitUntil { gate.waiting.value == 4 })
        // Four are being answered: the fifth is told so at once.
        #expect(await ask(clients[4], blob, record) == .failure(.busy))
        #expect(gate.waiting.value == 4)
        gate.open()
        for task in first { #expect(try await task.value == a.data("thumb")) }
        // A slot is free again.
        #expect(await ask(clients[4], blob, record) == .success(a.data("thumb")))
        await done(store)
    }

    @Test func aBlobNotNamedByItsRecordIsRefused() async throws {
        try await seedGroup()
        let (a, b) = (TestPhoto(seed: 1), TestPhoto(seed: 2))
        let first = try await seed(photoPost([a], by: owner, scope: group, at: 1_800_000_000_001))
        let second = try await seed(photoPost([b], by: owner, scope: group, at: 1_800_000_000_002))
        try await hold(a, for: first)
        try await hold(b, for: second)
        let store = makeStore()
        await start(store)
        let member = await peer(bea)
        let roster = try rosterEnvelope(owner, circle, [owner, me, bea, cal], nonce: nonce)

        #expect(await ask(member, a.hash("thumb"), second.id) == .failure(.notHeld), "held, but that post does not name it")
        #expect(await ask(member, a.hash("thumb"), RecordID(unchecked: Data(repeating: 7, count: 32))) == .failure(.notHeld))
        #expect(await ask(member, a.hash("thumb"), roster.id) == .failure(.notHeld), "a record that is not a post")
        #expect(fabric.blobTransfers(from: me.identity) == 0)
        #expect(await ask(member, a.hash("thumb"), first.id) == .success(a.data("thumb")))
        await done(store)
    }
}

import Foundation
import CryptoKit
import Testing
import ComposableArchitecture
import SocialKernel
import SocialNotify
import SocialStore
@testable import SocialFeatures

/// Shared by the feed lane's reducer tests (Composer, PostDetail, Feed).
enum FeedUITestKit {
    static let now = Date(timeIntervalSince1970: 1_764_547_200)
    static let nowMillis: UInt64 = 1_764_547_200_000

    static func envelope<Body: Codable & Equatable & Sendable>(
        _ body: Body, kind: RecordKind, scope: SocialKernel.Scope, issuedAt: UInt64, by signer: Signer
    ) throws -> RecordEnvelope {
        try #require(RecordEnvelope(try signer.sign(body, kind: kind, scope: scope, issuedAt: issuedAt)))
    }

    /// The real single-packet check, as the live client's inline/nudge decision makes it.
    static func travelsInline(_ record: RecordEnvelope) -> Bool {
        SyncPacket.inline(recordJSON: record.bytes)
            .encoded(signingWith: { _ in Data(count: 64) }, recipientSyncHash: Data(count: 16)) != nil
    }

    static func friends(_ person: IdentityHash) -> SocialKernel.Scope {
        .circle(FriendsCircle.id(of: person))
    }

    /// A photo as the encoder would hand it back: one deterministic blob per tier, named by its
    /// real SHA-256, so a blob store's `put` returns the id the post names.
    static func encoded(_ seed: UInt8, tiers: [String] = ["thumb", "screen", "full"]) -> EncodedPhoto {
        var blobs: [BlobID: Data] = [:]
        var entries: [MediaTier] = []
        for (index, name) in tiers.enumerated() {
            let bytes = Data([seed, UInt8(index)] + Array(name.utf8))
            let hash = Data(SHA256.hash(data: bytes))
            blobs[hash] = bytes
            entries.append(MediaTier(name: name, hash: hash, size: bytes.count, type: MediaTier.jpeg))
        }
        return EncodedPhoto(item: MediaItem(w: 40, h: 30, ph: Data([seed, 1, 2, 3, 4]), tiers: entries),
                            blobs: blobs)
    }

    /// The picked file a fake encoder turns into `encoded(seed)`.
    static func pick(_ seed: UInt8) -> Data { Data([seed]) }

    /// A picked file no encoder can read.
    static let unreadablePick = Data("not an image".utf8)

    /// Encodes `pick(seed)` as `encoded(seed)` and anything else as nil. A seed in `held` waits
    /// until its gate opens, so a test can make an earlier pick finish after a later one.
    static func encoder(held: [UInt8: Gate] = [:]) -> PhotoEncoder {
        PhotoEncoder(encode: { source, _ in
            guard source.count == 1, let seed = source.first else { return nil }
            if let gate = held[seed] { await gate.wait() }
            return encoded(seed)
        })
    }
}

/// Runs `base` and shows every action to `watch` the moment the store processes it (before `base`
/// reduces it), so a test can see what a feature handed up and what was true at that instant.
struct Watched<Base: Reducer>: Reducer {
    let base: Base
    let watch: @Sendable (Base.Action) -> Void

    init(base: Base, watch: @escaping @Sendable (Base.Action) -> Void) {
        self.base = base
        self.watch = watch
    }

    var body: some Reducer<Base.State, Base.Action> {
        Reduce { _, action in
            watch(action)
            return .none
        }
        base
    }
}

/// Holds a fake until the test opens it.
final class Gate: Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        (stream, continuation) = AsyncStream<Void>.makeStream()
    }

    func open() { continuation.finish() }

    func wait() async {
        for await _ in stream {}
    }
}

@MainActor
@Suite struct ComposerFeatureTests {
    let signer = Signer.ephemeral()
    var me: IdentityHash { signer.identity }

    func makeStore(_ state: ComposerFeature.State) -> TestStoreOf<ComposerFeature> {
        TestStore(initialState: state) {
            ComposerFeature()
        } withDependencies: { [signer] in
            $0.signer = signer
            $0.date.now = FeedUITestKit.now
        }
    }

    /// Captures the next `delegate(.publish)` the store emits.
    func receivePublish(_ store: TestStoreOf<ComposerFeature>,
                        assert: ((inout ComposerFeature.State) throws -> Void)? = nil) async -> RecordEnvelope? {
        var published: RecordEnvelope?
        await store.receive({ action in
            guard case let .delegate(.publish(envelope)) = action else { return false }
            published = envelope
            return true
        }, assert: assert)
        return published
    }

    @Test func theDefaultAudienceIsMyFriendsCircle() {
        let group = Circle(id: CircleID(unchecked: Data(repeating: 7, count: CircleID.length)), kind: .group,
                           owner: me, name: "Book club", members: [me], revision: 1)
        let state = ComposerFeature.State(me: me, groups: [group])
        #expect(state.audience == FeedUITestKit.friends(me))
        #expect(state.audienceLabel == "Friends")
        #expect(state.choices.map(\.label) == ["Public", "Friends", "Book club"])
        #expect(state.choices.map(\.scope) == [.publicLog(me), FeedUITestKit.friends(me), .circle(group.id)])
    }

    @Test func publicGroupsAreOfferedWithTheirLabel() async throws {
        let group = Circle(id: CircleID(unchecked: Data(repeating: 7, count: CircleID.length)), kind: .group,
                           owner: me, name: "Book club", members: [me], revision: 1)
        let square = Circle(id: CircleID(unchecked: Data(repeating: 8, count: CircleID.length)), kind: .open,
                            owner: me, name: "Town square", members: [me], revision: 1)
        let store = makeStore(ComposerFeature.State(me: me, groups: [square, group]))
        #expect(store.state.choices.map(\.label) == ["Public", "Friends", "Book club", "Town square (public)"])
        await store.send(.audienceSelected(.circle(square.id))) {
            $0.audience = .circle(square.id)
        }
        #expect(store.state.audienceLabel == "Town square (public)")
        await store.send(.binding(.set(\.text, "Hello square"))) {
            $0.text = "Hello square"
        }
        let published = try #require(await receivePublishAfterPost(store))
        #expect(published.scope == .circle(square.id))
    }

    func receivePublishAfterPost(_ store: TestStoreOf<ComposerFeature>) async -> RecordEnvelope? {
        store.exhaustivity = .off
        await store.send(.postTapped)
        return await receivePublish(store)
    }

    @Test func postingTrimsSignsInTheChosenScopeAndClearsTheText() async throws {
        let store = makeStore(ComposerFeature.State(me: me))
        await store.send(.audienceSelected(.publicLog(me))) {
            $0.audience = .publicLog(me)
        }
        await store.send(.binding(.set(\.text, "  Hello, world \n"))) {
            $0.text = "  Hello, world \n"
        }
        await store.send(.postTapped) {
            $0.text = ""
        }
        let envelope = try #require(await receivePublish(store))
        let record = try #require(envelope.decode(PostBody.self))
        #expect(record.body.text == "Hello, world")
        #expect(envelope.kind == .post)
        #expect(envelope.scope == .publicLog(me))
        #expect(envelope.author == me)
        #expect(envelope.issuedAt == FeedUITestKit.nowMillis)
    }

    /// Deliberate: the audience I picked stays for my next post in this session; a launch (a fresh
    /// app state) starts at Friends again.
    @Test func theChosenAudienceStaysAfterPostingAndALaunchStartsAtFriends() async throws {
        let store = makeStore(ComposerFeature.State(me: me))
        await store.send(.audienceSelected(.publicLog(me))) { $0.audience = .publicLog(me) }
        for text in ["first", "second"] {
            await store.send(.binding(.set(\.text, text))) { $0.text = text }
            await store.send(.postTapped) { $0.text = "" }
            let envelope = try #require(await receivePublish(store))
            #expect(envelope.scope == .publicLog(me))
            #expect(store.state.audienceLabel == "Public")
        }
        #expect(AppFeature.State(me: me).feed.composer.audience == FeedUITestKit.friends(me))
    }

    @Test func postingWithTheDefaultAudienceGoesToMyFriends() async throws {
        let store = makeStore(ComposerFeature.State(me: me))
        await store.send(.binding(.set(\.text, "hi"))) { $0.text = "hi" }
        await store.send(.postTapped) { $0.text = "" }
        let envelope = try #require(await receivePublish(store))
        #expect(envelope.scope == FeedUITestKit.friends(me))
    }

    @Test(arguments: ["", "  \n\t ", String(repeating: "x", count: 5_001)])
    func invalidTextIsRefusedAndPublishesNothing(raw: String) async {
        let store = makeStore(ComposerFeature.State(me: me))
        if !raw.isEmpty {
            await store.send(.binding(.set(\.text, raw))) {
                $0.text = raw
                $0.fitsOnePacket = raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
        await store.send(.postTapped) {
            $0.error = ComposerFeature.invalidTextMessage
        }
        // Exhaustive store: any published delegate would fail the test here.
    }

    @Test func fiveThousandCharactersIsAccepted() async throws {
        let text = String(repeating: "y", count: 5_000)
        let store = makeStore(ComposerFeature.State(me: me))
        await store.send(.binding(.set(\.text, text))) {
            $0.text = text
            $0.fitsOnePacket = false
        }
        await store.send(.postTapped) {
            $0.text = ""
            $0.fitsOnePacket = true
        }
        let envelope = try #require(await receivePublish(store))
        #expect(envelope.decode(PostBody.self)?.body.text == text)
    }

    /// The largest text that travels inline, found with the real `SyncPacket` check on records
    /// signed exactly as the composer signs them.
    func largestInlineLength(scope: SocialKernel.Scope) throws -> Int {
        func fits(_ n: Int) throws -> Bool {
            FeedUITestKit.travelsInline(try FeedUITestKit.envelope(
                PostBody(text: String(repeating: "a", count: n)), kind: .post, scope: scope,
                issuedAt: FeedUITestKit.nowMillis, by: signer))
        }
        var low = 1, high = 5_000
        #expect(try fits(low))
        #expect(try !fits(high))
        while high - low > 1 {
            let mid = (low + high) / 2
            if try fits(mid) { low = mid } else { high = mid }
        }
        return low
    }

    @Test func fitsOnePacketFlipsAtTheRealBoundary() async throws {
        let n = try largestInlineLength(scope: FeedUITestKit.friends(me))
        let fitting = String(repeating: "a", count: n)
        let store = makeStore(ComposerFeature.State(me: me))
        await store.send(.binding(.set(\.text, fitting + "a"))) {
            $0.text = fitting + "a"
            $0.fitsOnePacket = false
        }
        await store.send(.binding(.set(\.text, fitting))) {
            $0.text = fitting
            $0.fitsOnePacket = true
        }
        // Surrounding whitespace is trimmed before sending, so it does not count.
        await store.send(.binding(.set(\.text, "  " + fitting + "\n"))) {
            $0.text = "  " + fitting + "\n"
        }
    }

    @Test func anAudienceNotOnTheMenuIsIgnored() async {
        let store = makeStore(ComposerFeature.State(me: me))
        let stranger = Signer.ephemeral().identity
        await store.send(.audienceSelected(FeedUITestKit.friends(stranger)))
    }

    @Test func aFixedAudienceCannotBeChanged() async throws {
        let group = SocialKernel.Scope.circle(CircleID(unchecked: Data(repeating: 3, count: CircleID.length)))
        let store = makeStore(ComposerFeature.State(me: me, fixedAudience: group))
        #expect(store.state.audience == group)
        await store.send(.audienceSelected(.publicLog(me)))
        await store.send(.binding(.set(\.text, "hey"))) { $0.text = "hey" }
        await store.send(.postTapped) { $0.text = "" }
        let envelope = try #require(await receivePublish(store))
        #expect(envelope.scope == group)
    }

    // MARK: - Photos (plan 11, task 4)

    typealias Draft = ComposerFeature.Draft

    /// One `put` a composer made.
    struct Put: Equatable, Sendable {
        var id: BlobID
        var tier: String
        var record: RecordID
        var author: IdentityHash
        var mine: Bool
    }

    /// A blob store that keeps its bytes in memory and writes down every `put`.
    func recordingBlobs(_ puts: LockIsolated<[Put]>) -> BlobStore {
        var blobs = BlobStore.inMemory()
        let inner = blobs.put
        blobs.put = { bytes, tier, record, author, mine in
            let id = try await inner(bytes, tier, record, author, mine)
            puts.withValue { $0.append(Put(id: id, tier: tier, record: record, author: author, mine: mine)) }
            return id
        }
        return blobs
    }

    func makePhotoStore(
        _ state: ComposerFeature.State? = nil,
        encoder: PhotoEncoder = FeedUITestKit.encoder(),
        blobs: BlobStore = .inMemory(),
        limits: MediaLimits = .standard,
        onPublish: @escaping @Sendable () -> Void = {}
    ) -> TestStoreOf<ComposerFeature> {
        TestStore(initialState: state ?? ComposerFeature.State(me: me)) {
            // Runs the moment the composer hands the post up, so a test can see what was true then.
            Watched(base: ComposerFeature()) { action in
                if case .delegate(.publish) = action { onPublish() }
            }
        } withDependencies: { [signer] in
            $0.signer = signer
            $0.date.now = FeedUITestKit.now
            $0.uuid = .incrementing
            $0.photoEncoder = encoder
            $0.blobStore = blobs
            $0.mediaLimits = limits
        }
    }

    func draft(_ id: Int, _ seed: UInt8) -> Draft {
        Draft(id: UUID(id), encoded: FeedUITestKit.encoded(seed))
    }

    /// The first pick is still being read when two more are chosen and finish first: the strip
    /// still shows them in the order I picked them.
    @Test func pickedPhotosAppearInOrder() async {
        let slow = Gate()
        let store = makePhotoStore(encoder: FeedUITestKit.encoder(held: [1: slow]))
        await store.send(.photosPicked([FeedUITestKit.pick(1)])) {
            $0.photoOrder = [UUID(0)]
        }
        await store.send(.photosPicked([FeedUITestKit.pick(2), FeedUITestKit.pick(3)])) {
            $0.photoOrder = [UUID(0), UUID(1), UUID(2)]
        }
        await store.receive(\.photoEncoded) {
            $0.photos = [draft(1, 2)]
            $0.fitsOnePacket = false
        }
        await store.receive(\.photoEncoded) {
            $0.photos = [draft(1, 2), draft(2, 3)]
        }
        #expect(!store.state.canPost)   // one is still being read
        slow.open()
        await store.receive(\.photoEncoded) {
            $0.photos = [draft(0, 1), draft(1, 2), draft(2, 3)]
        }
        #expect(store.state.canPost)
    }

    /// Ten are taken without a word; the eleventh is dropped and I am told why.
    @Test func theEleventhIsDroppedWithAMessage() async {
        let store = makePhotoStore()
        let ten = (1...10).map { FeedUITestKit.pick(UInt8($0)) }
        await store.send(.photosPicked(ten)) {
            $0.photoOrder = (0..<10).map { UUID($0) }
        }
        for index in 0..<10 {
            await store.receive(\.photoEncoded) {
                $0.photos.append(draft(index, UInt8(index + 1)))
                $0.fitsOnePacket = false
            }
        }
        #expect(store.state.photoError == nil)
        await store.send(.photosPicked([FeedUITestKit.pick(11)])) {
            $0.photoError = "You can add up to 10 photos."
        }
        #expect(store.state.photos.count == 10)
    }

    /// Picking past the limit in one go keeps the first ones, in order, up to the limit.
    @Test func aPickThatOverflowsKeepsTheFirstOnesUpToTheLimit() async {
        var limits = MediaLimits.standard
        limits.maxPhotos = 2
        let store = makePhotoStore(limits: limits)
        await store.send(.photosPicked([1, 2, 3].map(FeedUITestKit.pick))) {
            $0.photoOrder = [UUID(0), UUID(1)]
            $0.photoError = "You can add up to 2 photos."
        }
        await store.receive(\.photoEncoded) {
            $0.photos = [draft(0, 1)]
            $0.fitsOnePacket = false
        }
        await store.receive(\.photoEncoded) {
            $0.photos = [draft(0, 1), draft(1, 2)]
        }
    }

    @Test func anUnreadablePickIsDroppedAndTheRestKept() async {
        let store = makePhotoStore()
        await store.send(.photosPicked([FeedUITestKit.pick(1), FeedUITestKit.unreadablePick, FeedUITestKit.pick(2)])) {
            $0.photoOrder = [UUID(0), UUID(1), UUID(2)]
        }
        await store.receive(\.photoEncoded) {
            $0.photos = [draft(0, 1)]
            $0.fitsOnePacket = false
        }
        await store.receive(\.photoEncoded) {
            $0.photoOrder = [UUID(0), UUID(2)]
            $0.photoError = "One photo couldn't be read."
        }
        await store.receive(\.photoEncoded) {
            $0.photos = [draft(0, 1), draft(2, 2)]
        }
        #expect(store.state.canPost)
    }

    @Test func removeTakesOneOut() async {
        var state = ComposerFeature.State(me: me)
        state.photos = [draft(0, 1), draft(1, 2), draft(2, 3)]
        state.photoOrder = [UUID(0), UUID(1), UUID(2)]
        state.fitsOnePacket = false
        let store = makePhotoStore(state)
        await store.send(.removePhotoTapped(UUID(1))) {
            $0.photos = [draft(0, 1), draft(2, 3)]
            $0.photoOrder = [UUID(0), UUID(2)]
        }
        await store.send(.removePhotoTapped(UUID(0))) {
            $0.photos = [draft(2, 3)]
            $0.photoOrder = [UUID(2)]
        }
        // The last one out: an empty composer says the reassuring thing again, and cannot post.
        await store.send(.removePhotoTapped(UUID(2))) {
            $0.photos = []
            $0.photoOrder = []
            $0.fitsOnePacket = true
        }
        #expect(!store.state.canPost)
    }

    @Test func aPhotoAloneCanBePosted() async throws {
        let store = makePhotoStore()
        #expect(!store.state.canPost)
        await store.send(.photosPicked([FeedUITestKit.pick(7)])) {
            $0.photoOrder = [UUID(0)]
        }
        await store.receive(\.photoEncoded) {
            $0.photos = [draft(0, 7)]
            $0.fitsOnePacket = false
        }
        #expect(store.state.text.isEmpty)
        #expect(store.state.canPost)
        await store.send(.postTapped) {
            $0.isPosting = true
        }
        await store.receive(\.posted) {
            $0.isPosting = false
            $0.photos = []
            $0.photoOrder = []
            $0.fitsOnePacket = true
        }
        let envelope = try #require(await receivePublish(store))
        let body = try #require(envelope.decode(PostBody.self)).body
        #expect(body.text == "")
        #expect(body.media == [FeedUITestKit.encoded(7).item])
        #expect(body.blobs.isEmpty)
        #expect(envelope.kind == .post)
        #expect(envelope.scope == FeedUITestKit.friends(me))
    }

    /// Every tier of every photo is in the blob store, marked mine and tied to the post, by the
    /// time the post is handed up to be sent: a reader who pulls it at once can be served.
    @Test func postingStoresEveryTierAsMineBeforePublishing() async throws {
        let puts = LockIsolated<[Put]>([])
        let putsAtPublish = LockIsolated<[Put]?>(nil)
        let blobs = recordingBlobs(puts)
        var state = ComposerFeature.State(me: me)
        state.text = "Look"
        state.photos = [draft(0, 1), draft(1, 2)]
        state.photoOrder = [UUID(0), UUID(1)]
        state.fitsOnePacket = false
        let store = makePhotoStore(state, blobs: blobs, onPublish: { putsAtPublish.setValue(puts.value) })
        store.exhaustivity = .off
        await store.send(.postTapped)
        let envelope = try #require(await receivePublish(store))
        let media = try #require(envelope.decode(PostBody.self)).body.media
        #expect(media == [FeedUITestKit.encoded(1).item, FeedUITestKit.encoded(2).item])

        let expected = media.flatMap { item in
            item.tiers.map { Put(id: $0.hash, tier: $0.name, record: envelope.id, author: me, mine: true) }
        }
        #expect(expected.count == 6)
        #expect(putsAtPublish.value == expected)
        #expect(await blobs.held() == Set(expected.map(\.id)))
        #expect(await blobs.rows().allSatisfy(\.mine))
        for tier in media.flatMap(\.tiers) {
            #expect(await blobs.refs(tier.hash) == [envelope.id])
        }
    }

    @Test func postingClearsTheDrafts() async throws {
        var state = ComposerFeature.State(me: me)
        state.text = "Two from today"
        state.photos = [draft(0, 1), draft(1, 2)]
        state.photoOrder = [UUID(0), UUID(1)]
        state.photoError = "One photo couldn't be read."
        state.fitsOnePacket = false
        let store = makePhotoStore(state)
        await store.send(.postTapped) {
            $0.isPosting = true
        }
        await store.receive(\.posted) {
            $0.isPosting = false
            $0.text = ""
            $0.photos = []
            $0.photoOrder = []
            $0.photoError = nil
            $0.fitsOnePacket = true
        }
        _ = try #require(await receivePublish(store))
        #expect(!store.state.canPost)
    }

    /// The blob store refuses: nothing is published, and the text and photos are still there.
    @Test func aFailedStoreKeepsTheDraftsAndPublishesNothing() async {
        struct Full: Error {}
        var blobs = BlobStore.inMemory()
        blobs.put = { _, _, _, _, _ in throw Full() }
        var state = ComposerFeature.State(me: me)
        state.text = "Look"
        state.photos = [draft(0, 1)]
        state.photoOrder = [UUID(0)]
        state.fitsOnePacket = false
        let store = makePhotoStore(state, blobs: blobs)
        await store.send(.postTapped) {
            $0.isPosting = true
        }
        await store.receive(\.postFailed) {
            $0.isPosting = false
            $0.error = ComposerFeature.photoStoreFailedMessage
        }
        #expect(store.state.photos.count == 1)
        #expect(store.state.text == "Look")
        // Exhaustive store: a published delegate would fail the test here.
    }

    /// A second tap while the tiers are being stored does not publish the post twice.
    @Test func aSecondTapWhilePostingDoesNothing() async {
        var state = ComposerFeature.State(me: me)
        state.photos = [draft(0, 1)]
        state.photoOrder = [UUID(0)]
        state.fitsOnePacket = false
        state.isPosting = true
        let store = makePhotoStore(state)
        #expect(!store.state.canPost)
        await store.send(.postTapped)
    }

    /// With a photo the post is never one packet, whatever the text.
    @Test func aPhotoPostNeverFitsOnePacket() async {
        var state = ComposerFeature.State(me: me)
        state.photos = [draft(0, 1)]
        state.photoOrder = [UUID(0)]
        state.fitsOnePacket = false
        let store = makePhotoStore(state)
        await store.send(.binding(.set(\.text, "hi"))) {
            $0.text = "hi"
        }
        #expect(!store.state.fitsOnePacket)
    }

    @Test func losingTheChosenGroupFallsBackToFriends() async {
        let group = Circle(id: CircleID(unchecked: Data(repeating: 9, count: CircleID.length)), kind: .group,
                           owner: me, name: "Hikers", members: [me], revision: 1)
        let store = makeStore(ComposerFeature.State(me: me, groups: [group]))
        await store.send(.audienceSelected(.circle(group.id))) {
            $0.audience = .circle(group.id)
        }
        await store.send(.groupsChanged([])) {
            $0.choices = Array($0.choices.prefix(2))
            $0.audience = FeedUITestKit.friends(me)
        }
    }
}

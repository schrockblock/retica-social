import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
import SocialNotify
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

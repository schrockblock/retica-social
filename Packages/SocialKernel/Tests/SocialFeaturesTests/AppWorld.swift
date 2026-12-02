import Foundation
import ComposableArchitecture
import SocialKernel
import SocialStore
import SocialMeshTestSupport
@testable import SocialFeatures

/// Several phones running the whole app on one in-memory network, for the friend and post
/// scenarios (`docs/testing/friend-scenarios.md`, `post-scenarios.md`).
///
/// Each phone is ONE real `AppFeature` store (onboarding, Sync, Feed, Friends, profiles, relay
/// settings, wired as shipped) with a real in-memory SQLite `RecordStore`, an ephemeral `Signer`, and
/// a `MeshClient` from `InMemoryFabric`. Only the edges are fake: the network, the clocks (one
/// `TestClock` for every phone, and one wall clock that moves with it), identity.
///
/// A phone is driven only through the actions its screens send, and assertions read what the
/// person sees (the feed's items, the Friends tab's lists, a profile).
///
/// Not modelled (a pass says nothing about these): the live mesh (paths, announces, encryption, wire
/// sizes beyond the inline check, Link timing), the push hub and APNs, a durable outbox (the fabric
/// queues for offline phones both ways; the live client does not survive a relaunch), clock skew
/// between phones, relaunch, and the SwiftUI views.
@MainActor
final class AppWorld {
    let fabric = InMemoryFabric()
    let clock = TestClock()
    /// The wall clock every phone reads; it moves 500 ms with each settle step.
    let wallClock = LockIsolated(Date(timeIntervalSince1970: 1_800_000_000))
    private(set) var phones: [AppPhone] = []

    /// A phone that has been through onboarding with `name`.
    func phone(_ name: String) async -> AppPhone {
        let phone = AppPhone(name: name, world: self)
        phones.append(phone)
        await phone.onboard()
        await settle()
        return phone
    }

    /// Advances both clocks in 500 ms steps until nothing has changed for 5 virtual seconds (longer
    /// than the 1 s + 3 s pull retries), or 120 virtual seconds pass.
    func settle() async {
        var last = await fingerprint()
        var stable = 0
        for _ in 0..<240 {
            await step()
            let now = await fingerprint()
            if now == last {
                stable += 1
                if stable >= 10 { return }
            } else {
                stable = 0
                last = now
            }
        }
    }

    /// Lets `seconds` of virtual time pass (so later posts are stamped later).
    func wait(seconds: Int) async {
        for _ in 0..<(seconds * 2) { await step() }
    }

    private func step() async {
        for _ in 0..<5 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(2))
        wallClock.withValue { $0 = $0.addingTimeInterval(0.5) }
        await clock.advance(by: .milliseconds(500))
        for _ in 0..<5 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(2))
    }

    private func fingerprint() async -> [Int] {
        var out: [Int] = []
        for phone in phones {
            out.append(fabric.deliveries(to: phone.me))
            out.append(fabric.pulls(by: phone.me))
            out.append(await phone.storedCount())
            out.append(phone.store.withState { $0.sync.held.count + $0.sync.pendingNudges.count })
            out.append(phone.store.withState { $0.feed.items.count + $0.friends.friendshipRecords.all.count })
        }
        return out
    }

    /// Packets delivered to and pulls made by every phone, summed: for cost assertions.
    var totalDeliveries: Int { phones.reduce(0) { $0 + fabric.deliveries(to: $1.me) } }
    var totalPulls: Int { phones.reduce(0) { $0 + fabric.pulls(by: $1.me) } }

    /// Makes `a` and `b` friends the way people do: `a` scans `b`'s code, `b` taps Accept.
    func befriend(_ a: AppPhone, _ b: AppPhone) async {
        a.scanCode(of: b)
        await settle()
        b.acceptRequest(from: a)
        await settle()
    }
}

/// One person's phone running the whole app.
@MainActor
final class AppPhone {
    let name: String
    let signer = Signer.ephemeral()
    var me: IdentityHash { signer.identity }
    let recordStore: RecordStore
    let store: StoreOf<AppFeature>
    private unowned let world: AppWorld

    init(name: String, world: AppWorld) {
        self.name = name
        self.world = world
        let recordStore = try! RecordStore.inMemory()
        self.recordStore = recordStore
        let mesh = world.fabric.register(signer.identity)
        let wallClock = world.wallClock
        store = Store(initialState: AppFeature.State(me: signer.identity, myPublicKey: signer.publicKey)) {
            AppFeature()
        } withDependencies: { [signer, clock = world.clock] in
            $0.signer = signer
            $0.meshClient = mesh
            $0.recordStore = recordStore
            $0.continuousClock = clock
            $0.date = DateGenerator { wallClock.value }
        }
    }

    // MARK: - What a person does (each is what a screen sends)

    /// Launch, then type a name in onboarding and tap Continue.
    func onboard() async {
        store.send(.task)
        _ = await poll { await MainActor.run { self.store.withState { $0.onboarding != nil } } }
        store.send(.onboarding(.presented(.binding(.set(\.name, name)))))
        store.send(.onboarding(.presented(.submitTapped)))
        _ = await poll { await MainActor.run { self.store.withState { $0.isLaunched } } }
    }

    /// My code as `My code` shows it.
    var code: String { ContactID(publicKey: signer.publicKey)!.uri }

    /// Friends tab > Scan, then their code pasted (or scanned).
    func scanCode(of other: AppPhone) {
        store.send(.friends(.scanTapped))
        store.send(.friends(.codeScanned(other.code)))
    }

    /// Friends tab > Requests > Accept.
    func acceptRequest(from other: AppPhone) {
        store.send(.friends(.accept(other.me)))
    }

    /// Friends tab > a row (request, sent or friend): their profile is pushed.
    func openProfileOnFriendsTab(_ person: IdentityHash) {
        store.send(.friends(.openProfile(person)))
    }

    /// The profile on top of the Friends tab's stack.
    var friendsTabProfile: ProfileFeature.State? {
        store.withState { $0.friends.path.last }
    }

    /// In the profile on top of the Friends tab's stack, tap a person in their friends list.
    func tapFriendInOpenProfile(_ person: IdentityHash) {
        guard let id = store.withState({ $0.friends.path.ids.last }) else { return }
        store.send(.friends(.path(.element(id: id, action: .friendTapped(person)))))
    }

    /// Add Friend on the profile on top of the Friends tab's stack.
    func tapAddFriendInOpenProfile() {
        guard let id = store.withState({ $0.friends.path.ids.last }) else { return }
        store.send(.friends(.path(.element(id: id, action: .addFriendTapped))))
    }

    /// Friends tab > their profile > Unfriend > Unfriend.
    func unfriend(_ other: AppPhone) {
        openProfileOnFriendsTab(other.me)
        guard let id = store.withState({ $0.friends.path.ids.last }) else { return }
        store.send(.friends(.path(.element(id: id, action: .unfriendTapped))))
        store.send(.friends(.path(.element(id: id, action: .confirmation(.presented(.unfriend))))))
    }

    /// Back to the Friends list.
    func closeFriendsTabProfiles() {
        guard let first = store.withState({ $0.friends.path.ids.first }) else { return }
        store.send(.friends(.path(.popFrom(id: first))))
    }

    enum Audience { case friends, everyone }

    /// The composer: pick the audience, type, Post. Returns the new post's id.
    @discardableResult
    func post(_ text: String, to audience: Audience = .friends) -> RecordID {
        let scope: SocialKernel.Scope = audience == .friends ? .circle(FriendsCircle.id(of: me)) : .publicLog(me)
        store.send(.feed(.composer(.audienceSelected(scope))))
        store.send(.feed(.composer(.binding(.set(\.text, text)))))
        store.send(.feed(.composer(.postTapped)))
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.withState { $0.feed.items.first { $0.author == me && $0.text == trimmed }!.id }
    }

    /// Tap a card in the feed (opens the post).
    func openPost(_ id: RecordID) {
        store.send(.feed(.postTapped(id)))
    }

    /// The open post: type a comment and Send.
    func comment(on id: RecordID, _ text: String) {
        openPost(id)
        store.send(.feed(.detail(.presented(.binding(.set(\.commentDraft, text))))))
        store.send(.feed(.detail(.presented(.commentSubmitted))))
    }

    /// The open post: tap a reaction.
    func react(on id: RecordID, _ emoji: String) {
        openPost(id)
        store.send(.feed(.detail(.presented(.reactionTapped(emoji)))))
    }

    /// The open post: Delete post > Delete.
    func delete(_ id: RecordID) {
        openPost(id)
        store.send(.feed(.detail(.presented(.deleteTapped(id)))))
        store.send(.feed(.detail(.presented(.confirmDelete(.presented(.delete(id)))))))
    }

    func goOffline() { world.fabric.setOnline(me, false) }
    func comeOnline() { world.fabric.setOnline(me, true) }

    // MARK: - What the person sees

    /// Feed tab: the posts' texts, top first.
    var feedTexts: [String] { store.withState { $0.feed.items.map(\.text) } }
    func feedItem(_ id: RecordID) -> FeedItem? { store.withState { $0.feed.items[id: id] } }
    func sees(_ id: RecordID) -> Bool { feedItem(id) != nil }

    /// Friends tab: Requests, Sent, Friends.
    var requests: [IdentityHash] { store.withState { $0.friends.visibleIncoming } }
    var sent: [IdentityHash] { store.withState { $0.friends.book.outgoing } }
    var friends: [IdentityHash] { store.withState { $0.friends.sortedFriends } }

    /// The friends list shown on `person`'s profile opened from the Friends tab; nil when the
    /// profile shows "visible once you're friends".
    func friendsListOnProfile(of person: AppPhone) -> [IdentityHash]? {
        openProfileOnFriendsTab(person.me)
        return friendsTabProfile?.friends
    }

    // MARK: - Internals

    func storedCount() async -> Int {
        (try? await recordStore.all(RecordKind.allCases).count) ?? 0
    }

    func stores(_ id: RecordID) async -> Bool {
        ((try? await recordStore.record(id)) ?? nil) != nil
    }
}

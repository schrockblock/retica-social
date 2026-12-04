import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
import SocialStore
import SocialMeshTestSupport
import SocialNotify
import SocialPush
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
/// sizes beyond the inline check, Link timing), the push hub and APNs, clock skew between phones,
/// and the SwiftUI views. Each phone has a real durable outbox and block list, kept across
/// `relaunch()`; by default the fabric queues for offline phones both ways, and
/// `offlinePackets = .lostUnlessResent` models the live client's short in-memory path wait.
///
/// Public groups (`PublicGroupScenarios`): every phone reads the world's `limits` (`\.spreadLimits`)
/// and has a real in-memory `MemberPagingStore` kept across `relaunch`; the shared `TestClock` drives
/// the reconcile timer (`advance(minutes:)`). A phone relaunched while asleep stays asleep, and the
/// hub keeps what it held for it (`InMemoryFabric.register`). Not modelled: real hub timing, radio
/// loss, and more than a dozen phones.
@MainActor
final class AppWorld {
    let fabric = InMemoryFabric()
    let clock = TestClock()
    /// The wall clock every phone reads; it moves 500 ms with each settle step.
    let wallClock = LockIsolated(Date(timeIntervalSince1970: 1_800_000_000))
    private(set) var phones: [AppPhone] = []
    /// The spread limits every phone reads (`\.spreadLimits`); the public-group scenarios shrink them.
    let limits: SpreadLimits

    init(limits: SpreadLimits = .standard) {
        self.limits = limits
    }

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

    /// Lets `minutes` of virtual time pass in 5-second steps (the reconcile timer fires on the
    /// shared clock), then settles.
    func advance(minutes: Int) async {
        for _ in 0..<(minutes * 12) { await step(by: 5) }
        await settle()
    }

    private func step(by seconds: Int = 0) async {
        for _ in 0..<5 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(2))
        let interval: Duration = seconds > 0 ? .seconds(seconds) : .milliseconds(500)
        wallClock.withValue { $0 = $0.addingTimeInterval(seconds > 0 ? TimeInterval(seconds) : 0.5) }
        await clock.advance(by: interval)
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
            out.append(phone.store.withState {
                $0.groups.groups.count + $0.groups.pending.count + $0.groups.book.circles.count + $0.groups.records.count
            })
            out.append(phone.store.withState {
                $0.groups.joining.count + $0.groups.invitations.count + $0.sync.paging.count + $0.sync.membersAsked.count
                    + $0.groups.book.open.values.reduce(0) { $0 + $1.participants.count + $1.banned.count }
                    + $0.sync.book.open.values.reduce(0) { $0 + $1.participants.count + $1.banned.count }
            })
        }
        return out
    }

    /// Packets delivered to and pulls made by every phone, summed: for cost assertions.
    var totalDeliveries: Int { phones.reduce(0) { $0 + fabric.deliveries(to: $1.me) } }
    var totalPulls: Int { phones.reduce(0) { $0 + fabric.pulls(by: $1.me) } }

    /// Each phone's durable outbox (a real in-memory SQLite `OutboxStore`), by identity: one per
    /// device, kept across `relaunch` like its record store.
    private var outboxes: [IdentityHash: OutboxStore] = [:]

    func outbox(of id: IdentityHash) -> OutboxStore {
        if let outbox = outboxes[id] { return outbox }
        let outbox = try! OutboxStore.inMemory()
        outboxes[id] = outbox
        return outbox
    }

    /// Each phone's member paging store (a real in-memory SQLite `MemberPagingStore`), kept across
    /// `relaunch` like its record store.
    private var pagingStores: [IdentityHash: MemberPagingStore] = [:]

    func pagingStore(of id: IdentityHash) -> MemberPagingStore {
        if let store = pagingStores[id] { return store }
        let store = try! MemberPagingStore.inMemory()
        pagingStores[id] = store
        return store
    }

    /// Moves the wall clock alone (no timers fire): days passing between scenes.
    func jumpWallClock(by seconds: TimeInterval) {
        wallClock.withValue { $0 = $0.addingTimeInterval(seconds) }
    }

    /// Makes `a` and `b` friends the way people do: `a` scans `b`'s code, `b` taps Accept.
    func befriend(_ a: AppPhone, _ b: AppPhone) async {
        a.scanCode(of: b)
        await settle()
        b.acceptRequest(from: a)
        await settle()
    }

    /// `owner` befriends each member, creates the group "Hill Street" with them, and each member
    /// taps Accept on the pending line. Returns the group's id.
    func group(_ name: String = "Hill Street", owner: AppPhone, members: [AppPhone]) async -> CircleID {
        for member in members { await befriend(owner, member) }
        let id = owner.createGroup(name, with: members)
        await settle()
        for member in members { member.acceptGroup(id) }
        await settle()
        return id
    }
}

/// One person's phone running the whole app.
@MainActor
final class AppPhone {
    let name: String
    let signer = Signer.ephemeral()
    var me: IdentityHash { signer.identity }
    let recordStore: RecordStore
    /// This device's local group acceptances (kept across `relaunch`).
    let acceptances = GroupAcceptances.inMemory()
    /// Every notification snapshot the app wrote, oldest first.
    let snapshots = LockIsolated<[NotifySnapshot]>([])
    /// This device's block list (a real in-memory SQLite `BlockStore`, kept across `relaunch`).
    let blockStore = try! BlockStore.inMemory()
    private(set) var store: StoreOf<AppFeature>
    private unowned let world: AppWorld

    init(name: String, world: AppWorld) {
        self.name = name
        self.world = world
        let recordStore = try! RecordStore.inMemory()
        self.recordStore = recordStore
        store = Self.makeStore(signer: signer, recordStore: recordStore, acceptances: acceptances,
                               snapshots: snapshots, blockStore: blockStore, world: world)
    }

    private static func makeStore(signer: Signer, recordStore: RecordStore, acceptances: GroupAcceptances,
                                  snapshots: LockIsolated<[NotifySnapshot]>, blockStore: BlockStore,
                                  world: AppWorld) -> StoreOf<AppFeature> {
        let mesh = world.fabric.register(signer.identity)
        let outboxStore = world.outbox(of: signer.identity)
        let pagingStore = world.pagingStore(of: signer.identity)
        let limits = world.limits
        let wallClock = world.wallClock
        // As `AppRuntime`: one blocked set per launch, read by the mesh decorator, filled by the app
        // from the block store (a fresh one on relaunch, so a kept block must be reloaded).
        let blockedPeople = BlockedPeople()
        return Store(initialState: AppFeature.State(me: signer.identity, myPublicKey: signer.publicKey)) {
            AppFeature()
        } withDependencies: { [clock = world.clock] in
            $0.signer = signer
            $0.meshClient = mesh.blocking(blockedPeople)
            $0.blockStore = blockStore
            $0.blockedPeople = blockedPeople
            $0.recordStore = recordStore
            $0.outboxStore = outboxStore
            $0.memberPagingStore = pagingStore
            $0.spreadLimits = limits
            $0.continuousClock = clock
            $0.date = DateGenerator { wallClock.value }
            $0.groupAcceptances = acceptances
            // A group's id nonce: random, as on a phone, so every phone's groups differ.
            $0.uuid = UUIDGenerator { UUID() }
            $0.notifySnapshotWriter = NotifySnapshotWriter { snapshot in
                snapshots.withValue { $0.append(snapshot) }
            }
        }
    }

    /// The notification snapshot as last written.
    var snapshot: NotifySnapshot? { snapshots.value.last }

    /// Quit and open the app again: a new `AppFeature` store over the same record store, keychain
    /// identity and local settings, re-registered on the fabric (the old store hears nothing more).
    func relaunch() async {
        store = Self.makeStore(signer: signer, recordStore: recordStore, acceptances: acceptances,
                               snapshots: snapshots, blockStore: blockStore, world: world)
        store.send(.task)
        _ = await poll { await MainActor.run { self.store.withState { $0.isLaunched } } }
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

    enum Audience: Equatable { case friends, everyone, group(CircleID) }

    /// The composer: pick the audience, type, Post. Returns the new post's id.
    @discardableResult
    func post(_ text: String, to audience: Audience = .friends) -> RecordID {
        let scope: SocialKernel.Scope = switch audience {
        case .friends: .circle(FriendsCircle.id(of: me))
        case .everyone: .publicLog(me)
        case let .group(id): .circle(id)
        }
        store.send(.feed(.composer(.audienceSelected(scope))))
        store.send(.feed(.composer(.binding(.set(\.text, text)))))
        store.send(.feed(.composer(.postTapped)))
        return myNewestPost(text, in: scope)
    }

    /// The id of the post I just made with `text`, from what the feed took in (shown or not, so a
    /// scenario whose post is hidden fails on its assertions instead of crashing here).
    private func myNewestPost(_ text: String, in scope: SocialKernel.Scope) -> RecordID {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let mine = store.withState { state in
            state.feed.records.values.map(\.envelope)
                .filter { $0.author == me && $0.kind == .post && $0.decode(PostBody.self)?.body.text == trimmed }
                .max { ($0.issuedAt, $0.id) < ($1.issuedAt, $1.id) }
        }
        guard let mine else {
            Issue.record("\(name) has no post \"\(trimmed.prefix(30))\"")
            return RecordID(unchecked: Data(count: RecordID.length))
        }
        if mine.scope != scope { Issue.record("\(name)'s post went to \(mine.scope.wire), not \(scope.wire)") }
        return mine.id
    }

    /// The feed composer's audience menu, in order.
    var audienceChoices: [String] { store.withState { $0.feed.composer.choices.map(\.label) } }

    /// The badge on a post card in the feed.
    func badge(_ id: RecordID) -> String? {
        store.withState { state in state.feed.items[id: id].map { state.feed.audienceLabel(for: $0) } }
    }

    // MARK: - Groups tab

    /// Groups tab > New group: a name, the friends ticked, Create. Returns the new group's id.
    @discardableResult
    func createGroup(_ name: String, with members: [AppPhone]) -> CircleID {
        store.send(.groups(.newGroupTapped))
        store.send(.groups(.newGroup(.presented(.binding(.set(\.name, name))))))
        for member in members {
            store.send(.groups(.newGroup(.presented(.friendToggled(member.me)))))
        }
        store.send(.groups(.newGroup(.presented(.createTapped))))
        guard let id = store.withState({ $0.groups.book.circles.values.first { $0.name == name && $0.owner == me }?.id }) else {
            Issue.record("\(name) was not created")
            return CircleID(unchecked: Data(count: CircleID.length))
        }
        return id
    }

    /// The Groups tab's list (accepted and my own), and the pending lines at its top.
    var groupIDs: [CircleID] { store.withState { Array($0.groups.groups.ids) } }
    var pendingGroupIDs: [CircleID] { store.withState { Array($0.groups.pending.ids) } }
    var pendingLines: [String] {
        store.withState { state in state.groups.pending.map { state.groups.pendingLine(for: $0) } }
    }
    func group(_ id: CircleID) -> SocialKernel.Circle? { store.withState { $0.groups.groups[id: id] } }

    func acceptGroup(_ id: CircleID) { store.send(.groups(.acceptTapped(id))) }
    func declineGroup(_ id: CircleID) { store.send(.groups(.declineTapped(id))) }

    /// Groups tab > the group: its page.
    func openGroup(_ id: CircleID) {
        if store.withState({ $0.groups.detail?.circle.id }) != id {
            store.send(.groups(.groupTapped(id)))
        }
    }

    /// The open group page's posts, top first.
    func groupPageTexts(_ id: CircleID) -> [String] {
        openGroup(id)
        return store.withState { $0.groups.detail?.items.map(\.text) ?? [] }
    }

    /// The group page > Members, then `action` there.
    func inMemberList(of id: CircleID, _ action: GroupMembersFeature.Action) {
        openGroup(id)
        if store.withState({ $0.groups.detail?.members == nil }) {
            store.send(.groups(.detail(.presented(.membersTapped))))
        }
        store.send(.groups(.detail(.presented(.members(.presented(action))))))
    }

    func addToGroup(_ id: CircleID, _ people: [AppPhone]) { inMemberList(of: id, .addTapped(Set(people.map(\.me)))) }
    func removeFromGroup(_ id: CircleID, _ person: AppPhone) { inMemberList(of: id, .removeTapped(person.me)) }
    func renameGroup(_ id: CircleID, to name: String) { inMemberList(of: id, .renameTapped(name)) }
    func deleteGroup(_ id: CircleID) { inMemberList(of: id, .deleteTapped) }
    func leaveGroup(_ id: CircleID) { inMemberList(of: id, .leaveTapped) }

    /// The member list's names, as the open group's members.
    func members(of id: CircleID) -> Set<IdentityHash>? { group(id)?.members }

    /// A row in the member list: that person's profile is presented.
    func tapMember(_ person: AppPhone, in id: CircleID) { inMemberList(of: id, .memberTapped(person.me)) }

    /// The profile presented over the tabs (from a feed, a post or a member list).
    var presentedProfile: ProfileFeature.State? { store.withState { $0.profile } }
    func tapAddFriendInPresentedProfile() { store.send(.profile(.presented(.addFriendTapped))) }

    /// The open group page's composer: type, Post. Returns the new post's id.
    @discardableResult
    func postOnGroupPage(_ id: CircleID, _ text: String) -> RecordID {
        openGroup(id)
        store.send(.groups(.detail(.presented(.composer(.binding(.set(\.text, text)))))))
        store.send(.groups(.detail(.presented(.composer(.postTapped)))))
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let item = store.withState({ $0.groups.detail?.items.first { $0.author == me && $0.text == trimmed } }) else {
            Issue.record("\(name) has no post \"\(trimmed.prefix(30))\" on the group page")
            return RecordID(unchecked: Data(count: RecordID.length))
        }
        return item.id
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

// MARK: - Public groups (`PublicGroupScenarios`, `docs/testing/public-group-scenarios.md`)

extension AppPhone {
    /// Groups tab > New group: a name, "Public group" on, Create. Returns the new group's id.
    @discardableResult
    func createPublicGroup(_ name: String) -> CircleID {
        store.send(.groups(.newGroupTapped))
        store.send(.groups(.newGroup(.presented(.binding(.set(\.name, name))))))
        store.send(.groups(.newGroup(.presented(.binding(.set(\.isPublic, true))))))
        store.send(.groups(.newGroup(.presented(.createTapped))))
        guard let id = store.withState({
            $0.groups.book.circles.values.first { $0.name == name && $0.owner == me && $0.kind == .open }?.id
        }) else {
            Issue.record("public group \(name) was not created")
            return CircleID(unchecked: Data(count: CircleID.length))
        }
        return id
    }

    /// The names of the groups on `person`'s profile (presented over the tabs, as a tap on their
    /// name does: `openProfile(_:)`), once opening it has fetched their public log.
    func profileGroups(of person: AppPhone) async -> [String] {
        openProfile(person)
        await world.settle()
        return presentedProfile?.groupCards.map(\.name) ?? []
    }

    /// The button on group `group`'s card in the presented profile ("Join", "Joined", "Joining…").
    func cardButton(_ group: CircleID) -> String? {
        guard let profile = presentedProfile, let pointer = profile.groupCards.first(where: { $0.circle == group })
        else { return nil }
        return profile.cardStatus(pointer).title
    }

    /// Join on group `group`'s card in the presented profile.
    func tapJoinInPresentedProfile(_ group: CircleID) {
        guard let pointer = presentedProfile?.groupCards.first(where: { $0.circle == group }) else {
            Issue.record("\(name) sees no card for that group on the presented profile")
            return
        }
        store.send(.profile(.presented(.joinGroupTapped(pointer))))
    }

    /// Open `person`'s profile, wait for their cards, tap Join on `group`'s.
    func joinFromProfile(of person: AppPhone, group: CircleID) async {
        openProfile(person)
        await world.settle()
        tapJoinInPresentedProfile(group)
    }

    /// The group page > Members > Invite friends, these picked.
    func invite(_ people: [AppPhone], to group: CircleID) { inMemberList(of: group, .inviteTapped(Set(people.map(\.me)))) }

    /// The Groups tab's invitation lines ("<Sender> invited you to <Name>").
    var invitationLines: [String] {
        store.withState { state in state.groups.invitations.map { state.groups.invitationLine(for: $0) } }
    }

    /// Join on the invitation to `group` in the Groups tab.
    func joinInvitation(_ group: CircleID) {
        guard let invitation = store.withState({ $0.groups.invitations[id: group] }) else {
            Issue.record("\(name) has no invitation to that group")
            return
        }
        store.send(.groups(.joinTapped(invitation.pointer, via: invitation.from)))
    }

    /// Decline on the invitation to `group`.
    func declineInvitation(_ group: CircleID) { store.send(.groups(.declineInvitationTapped(group))) }

    /// The "Share code" on group `group`'s page: the code's text (nil for a private group).
    func shareCode(_ group: CircleID) -> String? {
        openGroup(group)
        return store.withState { $0.groups.detail?.shareLink?.uri }
    }

    /// Friends tab > Scan, then `other`'s Share code for `group`.
    func scanGroupCode(of other: AppPhone, group: CircleID) {
        guard let uri = other.shareCode(group) else {
            Issue.record("\(other.name) has no share code for that group")
            return
        }
        store.send(.friends(.scanTapped))
        store.send(.friends(.codeScanned(uri)))
    }

    /// Members > a row > "Remove from group".
    func ban(_ person: AppPhone, in group: CircleID) { inMemberList(of: group, .banTapped(person.me)) }
    /// Members > Removed people > Restore.
    func restore(_ person: AppPhone, in group: CircleID) { inMemberList(of: group, .restoreTapped(person.me)) }
    /// Members > a row > "Make moderator" (or "Remove as moderator").
    func makeModerator(_ person: AppPhone, in group: CircleID, _ isModerator: Bool = true) {
        inMemberList(of: group, .setModerator(person.me, isModerator))
    }

    /// The names in the Groups tab's "Joining…" rows.
    var joiningNames: [String] { store.withState { $0.groups.joiningList.map(\.pointer.name) } }

    /// The group page's header count ("3 members", "3 members known").
    func memberCountText(_ group: CircleID) -> String? {
        openGroup(group)
        return store.withState { $0.groups.detail?.memberCountText }
    }

    /// Who the group page's member list shows as taking part (moderators and members).
    func pageParticipants(_ group: CircleID) -> Set<IdentityHash>? {
        openGroup(group)
        return store.withState { $0.groups.detail?.participants }
    }

    /// Who the group page's member list shows under "Removed people".
    func pageRemoved(_ group: CircleID) -> Set<IdentityHash>? {
        openGroup(group)
        return store.withState { $0.groups.detail?.banned }
    }

    /// Who the sync layer sends to and accepts from in `group` (its own fold of membership).
    func syncParticipants(_ group: CircleID) -> Set<IdentityHash> {
        store.withState { $0.sync.book.participants(of: group) }
    }

    /// The phone sleeps: off the air, packets for it held by the hub until it wakes.
    func sleep() { goOffline() }
    /// The phone wakes: back on the air, the hub hands over what it held.
    func wake() { comeOnline() }

    /// My newest stored record of `kind` in `scope`, if any.
    func newestRecord(_ kind: RecordKind, in scope: SocialKernel.Scope) async -> RecordEnvelope? {
        let records = (try? await recordStore.records(scope)) ?? []
        return records.filter { $0.kind == kind && $0.author == me }.max { ($0.issuedAt, $0.id) < ($1.issuedAt, $1.id) }
    }
}

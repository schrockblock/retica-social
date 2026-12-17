import Foundation
import CryptoKit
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
///
/// Photos (`PhotoScenarios`, `docs/testing/photo-scenarios.md`): every phone reads the world's
/// `media` limits (`\.mediaLimits`; one phone can be given its own), has its OWN in-memory
/// `BlobStore` and `PhotoReader` kept across `relaunch`, and a fake `PhotoEncoder` that turns a
/// `Picture` into tiers of the byte counts it names (nothing here is a real image). Blobs cross the
/// fabric at once. `lockPhone()` models the app target's `MeshHost` (`setActive(false)`,
/// `holdAfterPhotoPost`, `stopIfIdle`): the same few lines, on the shared clock, started by the
/// `holdForPhotoPost` delegate the real `AppFeature` emits. Not modelled: the time a blob takes, a
/// transfer failing part-way, the live runtime's own limit on sends at once, an unidentified blob
/// requester, real JPEG encoding and decoding, the views (what a tile shows is `PhotoTiers.choose`
/// over the app's state, with the bytes read back through the phone's `PhotoReader` and hashed),
/// iOS ending a background task early, `MeshHost` itself, and a push waking a locked author's phone.
///
/// Seeds (`PhotoScenarios`, "Seeds fetch `screen` on receipt"): every phone runs the real seed rule
/// (`SyncFeature` reports `photoPostSeeded`, `MediaFeature` fetches). A phone whose app is not
/// running is modelled only as a phone off the air (`sleep()`); a phone that is on the air always
/// runs its app, so "the seed's app was not running" has no separate model here.
///
/// Events (`EventScenarios`, `docs/testing/event-scenarios.md`): every phone has its OWN calendar
/// (`\.calendar`, UTC unless the scenario gives a time zone) and its OWN app storage
/// (`\.defaultAppStorage`, where the Public-answer "yes" is remembered), both kept across
/// `relaunch`. A notification is what the shipped `NotifyJudge` says for the packet the mesh would
/// send (inline or nudge, by `InMemoryFabric.travelsInline`), against a snapshot the phone wrote.
/// Not modelled: the notification extension process itself, the views (the event block, the form,
/// "Coming up"'s `TimelineView`), the calendar sheet, and a phone's clock or time zone changing
/// while it runs.
@MainActor
final class AppWorld {
    let fabric = InMemoryFabric()
    let clock = TestClock()
    /// The wall clock every phone reads; it moves 500 ms with each settle step.
    let wallClock = LockIsolated(Date(timeIntervalSince1970: 1_800_000_000))
    private(set) var phones: [AppPhone] = []
    /// The spread limits every phone reads (`\.spreadLimits`); the public-group scenarios shrink them.
    let limits: SpreadLimits
    /// The photo limits every phone reads (`\.mediaLimits`) unless it was given its own.
    let media: MediaLimits

    init(limits: SpreadLimits = .standard, media: MediaLimits = .standard) {
        self.limits = limits
        self.media = media
    }

    /// A phone that has been through onboarding with `name`. `media`: photo limits for this phone
    /// alone (a phone with a smaller cache, say). `timeZone`: the zone this phone's calendar is
    /// in (UTC unless a scenario puts the phone somewhere else).
    func phone(_ name: String, media: MediaLimits? = nil, timeZone: TimeZone = TimeZone(identifier: "UTC")!) async -> AppPhone {
        let phone = AppPhone(name: name, world: self, media: media ?? self.media, timeZone: timeZone)
        phones.append(phone)
        await phone.onboard()
        await settle()
        return phone
    }

    /// Lets `seconds` of virtual time pass in 500 ms steps, without waiting for quiet.
    func advance(seconds: Int) async {
        await wait(seconds: seconds)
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

    /// One 500 ms step of virtual time.
    func tick() async {
        await step()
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
            // Photos: what is held, wanted, being fetched or failed, and the composer at work.
            out.append(await phone.blobStore.held().count)
            out.append(phone.store.withState {
                $0.media.held.count + $0.media.fetching.count * 7 + $0.media.failed.count * 13
                    + $0.media.wants.count * 17 + $0.media.queue.count * 19 + $0.media.thumbsStoring * 23
                    + ($0.feed.composer.isPosting ? 29 : 0) + $0.feed.composer.encodingCount * 31
            })
        }
        out.append(fabric.blobRequests.count)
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
    /// This device's storage under the record store: it can be full, or fail to read the rosters.
    let disk = PhoneDisk()
    /// This device's local group acceptances (kept across `relaunch`).
    let acceptances = GroupAcceptances.inMemory()
    /// This device's hidden words (kept across `relaunch`).
    let hiddenWords = HiddenWordsStore.inMemory()
    /// Every notification snapshot the app wrote, oldest first.
    let snapshots = LockIsolated<[NotifySnapshot]>([])
    /// This device's block list (a real in-memory SQLite `BlockStore`, kept across `relaunch`).
    let blockStore = try! BlockStore.inMemory()
    private(set) var store: StoreOf<AppFeature>
    unowned let world: AppWorld
    /// The photo limits this phone reads.
    let mediaLimits: MediaLimits
    /// This device's photo files (its own in-memory `BlobStore`, kept across `relaunch`), as the
    /// app reads them: through `readGate`.
    let blobStore: BlobStore
    /// Holds this phone's reads of photo bytes while closed (a slow disk): `BlobReadGate`.
    let readGate = BlobReadGate()
    /// What this phone's photo tiles read bytes through (the app installs the blob store on launch).
    let photoReader = PhotoReader()
    /// This launch's client on the fabric, undecorated: for asking another phone directly, as
    /// someone with their own software could.
    private(set) var mesh: MeshClient
    /// This launch's radio: on the air or off, and the hold after a photo post.
    private(set) var radio: PhoneRadio
    /// This device's calendar (`\.calendar`): its own time zone, kept across `relaunch`. Events
    /// read it for "over" (`EventDetails.over(in:)`) and the next whole hour.
    let calendar: Calendar
    /// This device's app storage (`\.defaultAppStorage`, its own in-memory suite, kept across
    /// `relaunch`): the Public-answer "yes" is remembered here, per device.
    let appStorage = UserDefaults.inMemory

    init(name: String, world: AppWorld, media: MediaLimits, timeZone: TimeZone) {
        self.name = name
        self.world = world
        mediaLimits = media
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        self.calendar = calendar
        var recordStore = try! RecordStore.inMemory()
        let (append, all) = (recordStore.append, recordStore.all)
        recordStore.append = { [disk] record, receivedAt in
            try disk.write()
            return try await append(record, receivedAt)
        }
        recordStore.all = { [disk] kinds in
            try disk.read(kinds)
            return try await all(kinds)
        }
        self.recordStore = recordStore
        var blobs = BlobStore.inMemory()
        let read = blobs.data
        blobs.data = { [readGate] id in
            await readGate.pass(id)
            return await read(id)
        }
        blobStore = blobs
        radio = PhoneRadio(me: signer.identity, world: world, hold: media.postHold)
        (store, mesh) = Self.makeStore(signer: signer, recordStore: recordStore, acceptances: acceptances,
                                       hiddenWords: hiddenWords,
                                       snapshots: snapshots, blockStore: blockStore, blobStore: blobs,
                                       photoReader: photoReader, media: media, radio: radio,
                                       calendar: calendar, appStorage: appStorage, world: world)
    }

    private static func makeStore(signer: Signer, recordStore: RecordStore, acceptances: GroupAcceptances,
                                  hiddenWords: HiddenWordsStore,
                                  snapshots: LockIsolated<[NotifySnapshot]>, blockStore: BlockStore,
                                  blobStore: BlobStore, photoReader: PhotoReader, media: MediaLimits,
                                  radio: PhoneRadio, calendar: Calendar, appStorage: UserDefaults,
                                  world: AppWorld) -> (StoreOf<AppFeature>, MeshClient) {
        let mesh = world.fabric.register(signer.identity)
        let outboxStore = world.outbox(of: signer.identity)
        let pagingStore = world.pagingStore(of: signer.identity)
        let limits = world.limits
        let wallClock = world.wallClock
        // As `AppRuntime`: one blocked set per launch, read by the mesh decorator, filled by the app
        // from the block store (a fresh one on relaunch, so a kept block must be reloaded).
        let blockedPeople = BlockedPeople()
        let store = Store(initialState: AppFeature.State(me: signer.identity, myPublicKey: signer.publicKey)) {
            AppFeature()
            // As `AppRuntime`: I published a photo post, so the radio holds for a while.
            Reduce<AppFeature.State, AppFeature.Action> { _, action in
                guard case .media(.delegate(.holdForPhotoPost)) = action else { return .none }
                return .run { _ in await radio.holdAfterPhotoPost() }
            }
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
            $0.hiddenWordsStore = hiddenWords
            // A group's id nonce: random, as on a phone, so every phone's groups differ.
            $0.uuid = UUIDGenerator { UUID() }
            $0.notifySnapshotWriter = NotifySnapshotWriter { snapshot in
                snapshots.withValue { $0.append(snapshot) }
            }
            $0.mediaLimits = media
            $0.blobStore = blobStore
            $0.photoReader = photoReader
            $0.photoEncoder = Picture.encoder
            $0.calendar = calendar
            $0.defaultAppStorage = appStorage
        }
        return (store, mesh)
    }

    /// The notification snapshot as last written.
    var snapshot: NotifySnapshot? { snapshots.value.last }

    /// Quit and open the app again: a new `AppFeature` store over the same record store, keychain
    /// identity, photo files and local settings, re-registered on the fabric (the old store hears
    /// nothing more). A new process has a new radio: whatever hold the old one had is gone.
    func relaunch() async {
        radio.end()
        radio = PhoneRadio(me: signer.identity, world: world, hold: mediaLimits.postHold)
        (store, mesh) = Self.makeStore(signer: signer, recordStore: recordStore, acceptances: acceptances,
                                       hiddenWords: hiddenWords,
                                       snapshots: snapshots, blockStore: blockStore, blobStore: blobStore,
                                       photoReader: photoReader, media: mediaLimits, radio: radio,
                                       calendar: calendar, appStorage: appStorage, world: world)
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

    /// Me > Hidden words: type `word`, Add.
    func hide(_ word: String) {
        store.send(.hiddenWords(.binding(.set(\.newWord, word))))
        store.send(.hiddenWords(.addTapped))
    }

    /// Me > Hidden words: Remove beside `word`.
    func unhide(_ word: String) { store.send(.hiddenWords(.removeTapped(word))) }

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

// MARK: - Photos (`PhotoScenarios`, `docs/testing/photo-scenarios.md`)

/// A picture in the photo library, for the fake encoder: its tiers are made-up bytes of the byte
/// counts named here (`TestPhoto`), so the same picture always gives the same blobs. A nil tier is
/// left out, as the real encoder leaves out a tier a small picture does not need. The counts are
/// taken as given, even above a tier's cap: that is how a scenario signs a tier no honest phone
/// would.
struct Picture: Codable, Equatable, Sendable {
    var seed: UInt8
    var thumb = 200
    var screen: Int? = 2_000
    var full: Int? = 5_000

    private static let marker = Data("PICTURE".utf8)

    /// The picked file, as the photo picker hands it to the composer.
    var source: Data { Self.marker + ((try? JSONEncoder().encode(self)) ?? Data()) }

    /// A picked file that is not an image.
    static let unreadable = Data("not a picture".utf8)

    var photo: TestPhoto {
        var tiers = [("thumb", thumb)]
        if let screen { tiers.append(("screen", screen)) }
        if let full { tiers.append(("full", full)) }
        return TestPhoto(seed: seed, tiers: tiers)
    }

    func hash(_ tier: String) -> BlobID { photo.hash(tier) }

    /// Every byte of this picture's tiers.
    var totalBytes: Int { thumb + (screen ?? 0) + (full ?? 0) }

    /// The fake `PhotoEncoder`: a `Picture`'s file becomes its tiers; anything else does not decode.
    static let encoder = PhotoEncoder(encode: { source, _ in
        guard source.starts(with: marker),
              let picture = try? JSONDecoder().decode(Picture.self, from: source.dropFirst(marker.count))
        else { return nil }
        let photo = picture.photo
        var blobs: [BlobID: Data] = [:]
        for (name, bytes) in photo.bytes { blobs[photo.hash(name)] = bytes }
        return EncodedPhoto(item: photo.item, blobs: blobs)
    })
}

/// A phone's storage under its record store. Full: every record is refused with an error, as SQLite
/// does, and what is held can still be read. Only records are modelled: the outbox, the block list
/// and the photo files go on working.
final class PhoneDisk: Sendable {
    struct Failure: Error {}

    let isFull = LockIsolated(false)
    /// The stored rosters cannot be read (Sync's load at launch).
    let rostersUnreadable = LockIsolated(false)
    /// How many times the app tried to store a record while it was full.
    let refusals = LockIsolated(0)

    func write() throws {
        guard isFull.value else { return }
        refusals.withValue { $0 += 1 }
        throw Failure()
    }

    func read(_ kinds: [RecordKind]) throws {
        if rostersUnreadable.value, kinds == [.roster] { throw Failure() }
    }
}

/// Holds a phone's reads of photo bytes while closed: a slow disk, so that answers to blob requests
/// take time and "how many at once" can be counted where the bytes are read. `close(only:)` holds
/// the reads of those blobs alone (a seeded post's screen size, while its thumbnail still goes out
/// with the post).
final class BlobReadGate: Sendable {
    private let closed = LockIsolated(false)
    private let only = LockIsolated<Set<BlobID>?>(nil)
    /// Reads waiting at the gate now, and the most at one moment.
    let waiting = LockIsolated(0)
    let peak = LockIsolated(0)

    func pass(_ id: BlobID? = nil) async {
        guard closed.value else { return }
        if let only = only.value, !(id.map(only.contains) ?? false) { return }
        let now = waiting.withValue { count -> Int in
            count += 1
            return count
        }
        peak.withValue { $0 = max($0, now) }
        while closed.value { try? await Task.sleep(for: .milliseconds(2)) }
        waiting.withValue { $0 -= 1 }
    }

    func close(only blobs: Set<BlobID>? = nil) {
        only.setValue(blobs)
        closed.setValue(true)
    }

    func open() { closed.setValue(false) }
}

/// One launch's radio, as the app target's `MeshHost` runs it (`AppRuntime.swift`: `setActive`,
/// `holdAfterPhotoPost`, `stopIfIdle`), on the world's clock and fabric: going to the background
/// takes the phone off the air unless a photo post's hold is running, in which case it goes off the
/// air when the hold ends. This is a copy of that logic, not that code: a pass here says the app
/// asked for the hold and what the hold then allows, not that `MeshHost` or iOS grants it.
@MainActor
final class PhoneRadio {
    private let me: IdentityHash
    private unowned let world: AppWorld
    private let hold: Duration
    private var isActive = true
    private var photoHolds = 0
    private var ended = false
    /// How many times the app asked for the hold (`holdForPhotoPost`).
    private(set) var holdsAsked = 0

    init(me: IdentityHash, world: AppWorld, hold: Duration) {
        self.me = me
        self.world = world
        self.hold = hold
    }

    func setActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        if active {
            world.fabric.setOnline(me, true)
        } else {
            stopIfIdle()
        }
    }

    func holdAfterPhotoPost() async {
        guard hold > .zero else { return }
        holdsAsked += 1
        photoHolds += 1
        try? await world.clock.sleep(for: hold)
        photoHolds -= 1
        stopIfIdle()
    }

    private func stopIfIdle() {
        guard !ended, !isActive, photoHolds == 0 else { return }
        world.fabric.setOnline(me, false)
    }

    /// The process quit: its holds end nothing.
    func end() { ended = true }
}

extension AppPhone {
    /// What another phone answered when asked for a blob directly.
    enum Asked: Equatable {
        case bytes(Data), refused, busy, unreachable
    }

    private func scope(of audience: Audience) -> SocialKernel.Scope {
        switch audience {
        case .friends: .circle(FriendsCircle.id(of: me))
        case .everyone: .publicLog(me)
        case let .group(id): .circle(id)
        }
    }

    private var myPostIDs: Set<RecordID> {
        store.withState { state in
            Set(state.feed.records.values.map(\.envelope).filter { $0.author == me && $0.kind == .post }.map(\.id))
        }
    }

    /// The composer: pick the audience, "Add photos" with these pictures, type, Post. Returns the
    /// new post's id once the composer has handed it up.
    @discardableResult
    func post(photos: [Picture], text: String = "", to audience: Audience = .friends) async -> RecordID {
        await post(picks: photos.map(\.source), text: text, to: audience)
    }

    /// The same with the picked files as given (one may not be an image).
    @discardableResult
    func post(picks: [Data], text: String = "", to audience: Audience = .friends) async -> RecordID {
        store.send(.feed(.composer(.audienceSelected(scope(of: audience)))))
        await pick(picks)
        return await tapPost(text: text)
    }

    /// The composer's "Add photos": these files are picked, and the strip fills.
    func pick(_ picks: [Data]) async {
        store.send(.feed(.composer(.photosPicked(picks))))
        _ = await poll { await MainActor.run { self.store.withState { $0.feed.composer.encodingCount == 0 } } }
    }

    /// Type (if anything) and tap Post on the composer as it stands. Returns the new post's id.
    @discardableResult
    func tapPost(text: String = "") async -> RecordID {
        let before = myPostIDs
        if !text.isEmpty { store.send(.feed(.composer(.binding(.set(\.text, text))))) }
        store.send(.feed(.composer(.postTapped)))
        _ = await poll { await MainActor.run { !self.myPostIDs.subtracting(before).isEmpty } }
        guard let id = myPostIDs.subtracting(before).first else {
            Issue.record("\(name)'s photo post was not published: \(composerError ?? composerPhotoError ?? "no error shown")")
            return RecordID(unchecked: Data(count: RecordID.length))
        }
        return id
    }

    /// The line under the composer's photo strip, and under its text.
    var composerPhotoError: String? { store.withState { $0.feed.composer.photoError } }
    var composerError: String? { store.withState { $0.feed.composer.error } }

    /// The feed scrolls so that these posts are on screen (the screen reports its photo posts).
    func scrollTo(_ posts: RecordID...) {
        store.send(.feed(.postsVisible(posts)))
    }

    /// Tap photo `photo` of `post` in the feed: the viewer opens on it.
    func open(photo: Int = 0, of post: RecordID) {
        store.send(.feed(.photoTapped(post, index: photo)))
    }

    func closeViewer() { store.send(.viewerClosed) }

    /// A post's photos as some screen of mine shows them (the feed, else the open group page).
    private func shownPhotos(of post: RecordID) -> [MediaItem]? {
        store.withState { $0.feed.items[id: post]?.media ?? $0.groups.detail?.items[id: post]?.media }
    }

    private func choice(of post: RecordID, photo: Int) -> PhotoTiers.Choice? {
        guard let items = shownPhotos(of: post), items.indices.contains(photo) else { return nil }
        return store.withState { state in
            let inViewer = state.viewer?.post == post && state.viewer?.index == photo
            return PhotoTiers.choose(items[photo], for: inViewer ? .viewer : .tile,
                                     held: state.media.held, failed: state.media.failed)
        }
    }

    /// What I see for photo `photo` of `post`: nil when no screen of mine shows that photo;
    /// "placeholder" when only the blur is drawn; else the tier drawn ("thumb", "screen", "full"):
    /// what the tile chooses (`PhotoTiers.choose`, in the viewer when it is open on that photo),
    /// with its bytes read back through this phone's `PhotoReader` and hashed. "unreadable" when the
    /// app says it holds a tier whose bytes are not there or are not that tier's.
    func shownTier(of post: RecordID, photo: Int = 0) async -> String? {
        guard let choice = choice(of: post, photo: photo) else { return nil }
        guard let tier = choice.show else { return "placeholder" }
        guard let bytes = await photoReader.data(tier.hash), Data(SHA256.hash(data: bytes)) == tier.hash,
              bytes.count == tier.size
        else { return "unreadable" }
        return tier.name
    }

    /// Whether the photo shows the small retry mark (a tier it wants failed).
    func hasRetryMark(of post: RecordID, photo: Int = 0) -> Bool {
        !(choice(of: post, photo: photo)?.retry.isEmpty ?? true)
    }

    /// Tap the retry mark.
    func tapRetry(of post: RecordID, photo: Int = 0) {
        for blob in choice(of: post, photo: photo)?.retry ?? [] { store.send(.media(.retryTapped(blob))) }
    }

    /// The photos of a post as my record store holds it (shown or not).
    func photos(of post: RecordID) async -> [MediaItem] {
        guard let record = try? await recordStore.record(post) else { return [] }
        return record.decode(PostBody.self)?.body.media ?? []
    }

    /// Whether this device's photo files include `blob`.
    func holds(_ blob: BlobID) async -> Bool {
        (await blobStore.held()).contains(blob)
    }

    /// Asks `other`'s phone for a blob directly, as anyone on the network can.
    func ask(_ other: AppPhone, for blob: BlobID, of record: RecordID, upTo maxBytes: Int = 1_000_000) async -> Asked {
        do {
            return .bytes(try await mesh.fetchBlob(blob, record, other.me, maxBytes) { _, _ in })
        } catch let error as BlobFetchError {
            return error == .busy ? .busy : .refused
        } catch {
            return .unreachable
        }
    }

    /// Lock the phone: the app goes to the background. Off the air at once, unless a photo post's
    /// hold is running (`PhoneRadio`), in which case off the air when it ends.
    func lockPhone() { radio.setActive(false) }
    /// Unlock: the app is in front again and on the air.
    func unlockPhone() { radio.setActive(true) }

    /// Whether the phone is on the air.
    var isOnAir: Bool {
        get async { await mesh.isOnline() }
    }

    /// How many times this launch asked for the hold after a photo post.
    var holdsAsked: Int { radio.holdsAsked }

    /// Blob requests I made that reached an online phone, whatever the answer.
    var blobAsks: [InMemoryFabric.BlobAsk] { world.fabric.blobRequests.filter { $0.requester == me } }
}

// MARK: - Failure messages

/// A failed `#expect` that mentions a phone or the world shows its name, not a dump of every
/// store, phone and outbox it reaches (megabytes per failure, and slow enough to stall a run).
extension AppPhone: CustomStringConvertible, CustomReflectable {
    nonisolated var description: String { "\(name)'s phone" }
    nonisolated var customMirror: Mirror { Mirror(self, children: [:]) }
}

extension AppWorld: CustomStringConvertible, CustomReflectable {
    nonisolated var description: String { "AppWorld" }
    nonisolated var customMirror: Mirror { Mirror(self, children: [:]) }
}

// MARK: - Events (`EventScenarios`, `docs/testing/event-scenarios.md`)

extension AppPhone {
    /// The composer: pick the audience, "Event", fill in the form, type the description (if any),
    /// Post. Returns the new post's id.
    @discardableResult
    func postEvent(_ title: String, start: UInt64, end: UInt64? = nil, place: String = "", text: String = "",
                   to audience: Audience = .friends) -> RecordID {
        let scope = scope(of: audience)
        store.send(.feed(.composer(.audienceSelected(scope))))
        store.send(.feed(.composer(.eventTapped)))
        let draft = EventDraft(title: title, start: Date(timeIntervalSince1970: TimeInterval(start)),
                               end: end.map { Date(timeIntervalSince1970: TimeInterval($0)) }, place: place)
        store.send(.feed(.composer(.binding(.set(\.event, draft)))))
        store.send(.feed(.composer(.binding(.set(\.text, text)))))
        store.send(.feed(.composer(.postTapped)))
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let mine = store.withState { state in
            state.feed.records.values.map(\.envelope)
                .filter { $0.author == me && $0.kind == .post && $0.decode(PostBody.self)?.body.event?.title == trimmed }
                .max { ($0.issuedAt, $0.id) < ($1.issuedAt, $1.id) }
        }
        guard let mine else {
            Issue.record("\(name) has no event \"\(trimmed.prefix(30))\": \(composerError ?? "no error shown")")
            return RecordID(unchecked: Data(count: RecordID.length))
        }
        if mine.scope != scope { Issue.record("\(name)'s event went to \(mine.scope.wire), not \(scope.wire)") }
        return mine.id
    }

    /// The scope an audience posts in.
    func eventScope(_ audience: Audience) -> SocialKernel.Scope { scope(of: audience) }

    /// A card's "I'm going" (`going`) or "Can't go" (`cantGo`) in the feed; tapping my current
    /// answer takes it back. If the Public question comes up, `agree` taps its yes (else it is
    /// dismissed). Returns whether the question came up.
    @discardableResult
    func answer(_ post: RecordID, _ answer: RSVPBody.Answer, agree: Bool = true) -> Bool {
        store.send(.feed(.answerTapped(post, answer)))
        guard store.withState({ $0.feed.publicAnswerAlert != nil }) else { return false }
        if agree {
            store.send(.feed(.publicAnswerAlert(.presented(.answer(post, answer)))))
        } else {
            store.send(.feed(.publicAnswerAlert(.dismiss)))
        }
        return true
    }

    /// The same buttons on a card of the group page (in a public group the question that comes
    /// up first is answered yes). Returns whether it came up.
    @discardableResult
    func answerOnGroupPage(_ group: CircleID, _ post: RecordID, _ answer: RSVPBody.Answer) -> Bool {
        openGroup(group)
        store.send(.groups(.detail(.presented(.answerTapped(post, answer)))))
        guard store.withState({ $0.groups.detail?.publicAnswerAlert != nil }) else { return false }
        store.send(.groups(.detail(.presented(.publicAnswerAlert(.presented(.answer(post, answer)))))))
        return true
    }

    /// The same buttons on the post's own page (opened from the feed); the question, if it comes
    /// up, is answered yes. Returns whether it came up.
    @discardableResult
    func answerOnPostPage(_ post: RecordID, _ answer: RSVPBody.Answer) -> Bool {
        openPost(post)
        store.send(.feed(.detail(.presented(.answerTapped(post, answer)))))
        guard store.withState({ $0.feed.detail?.publicAnswerAlert != nil }) else { return false }
        store.send(.feed(.detail(.presented(.publicAnswerAlert(.presented(.answer(post, answer)))))))
        return true
    }

    /// The open post (from the feed) > "Edit event": the form filled in with `details`, Save,
    /// then Save on "Change this event?".
    func editEvent(_ post: RecordID, to details: EventDetails) {
        openPost(post)
        store.send(.feed(.detail(.presented(.editEventTapped))))
        guard store.withState({ $0.feed.detail?.eventEdit != nil }) else {
            Issue.record("\(name) has no Edit event on that post")
            return
        }
        store.send(.feed(.detail(.presented(.binding(.set(\.eventEdit, EventDraft(details)))))))
        store.send(.feed(.detail(.presented(.eventEditSaveTapped))))
        guard store.withState({ $0.feed.detail?.confirmEvent != nil }) else {
            Issue.record("\(name) was not asked to confirm the change")
            return
        }
        store.send(.feed(.detail(.presented(.confirmEvent(.presented(.save(details)))))))
    }

    /// The open post (from the feed) > "Cancel event" > "Cancel Event".
    func cancelEvent(_ post: RecordID) {
        openPost(post)
        store.send(.feed(.detail(.presented(.cancelEventTapped))))
        guard store.withState({ $0.feed.detail?.confirmEvent != nil }) else {
            Issue.record("\(name) has no Cancel event on that post")
            return
        }
        store.send(.feed(.detail(.presented(.confirmEvent(.presented(.cancel))))))
    }

    /// Whether the open post's page offers "Edit event" and "Cancel event".
    func offersEventChanges(_ post: RecordID) -> Bool {
        openPost(post)
        return store.withState { $0.feed.detail?.canChangeEvent ?? false }
    }

    /// The event block on a feed card, as this phone folds it; nil when the card is not shown or
    /// is not an event.
    func event(_ post: RecordID) -> FeedEvent? { feedItem(post)?.event }

    /// "Coming up": the ids of the events listed, soonest first, as the feed's row would list them
    /// at `now` (this phone's wall clock unless given).
    func upcoming(at now: Date? = nil) -> [RecordID] {
        store.withState { $0.feed.upcoming(now: now ?? world.wallClock.value, calendar: calendar).map(\.id) }
    }

    /// My stored records of `kind` in `scope`, oldest first.
    func myRecords(_ kind: RecordKind, in scope: SocialKernel.Scope) async -> [RecordEnvelope] {
        let records = (try? await recordStore.records(scope)) ?? []
        return records.filter { $0.kind == kind && $0.author == me }.sorted { ($0.issuedAt, $0.id) < ($1.issuedAt, $1.id) }
    }

    /// Hands `record` to this phone's sync layer as if it had just arrived from `sender`.
    func receive(_ record: RecordEnvelope, from sender: AppPhone) {
        store.send(.sync(.mesh(.recordReceived(record.bytes, from: sender.me))))
    }

    /// What this phone's notification extension would show for `record` arriving from `sender`:
    /// the packet the mesh would send (inline when it fits one packet, else a nudge), judged by the
    /// shipped `NotifyJudge` against the snapshot this phone last wrote, in this phone's time zone
    /// and en_GB.
    func notification(for record: RecordEnvelope, from sender: AppPhone? = nil) -> NotifyDecision {
        notification(for: record, from: sender, against: snapshot)
    }

    /// The same, judged against a snapshot this phone wrote earlier (one taken before the record
    /// reached the app: what a push arriving first would be judged against).
    func notification(for record: RecordEnvelope, from sender: AppPhone? = nil,
                      against snapshot: NotifySnapshot?) -> NotifyDecision {
        let from = sender?.me ?? record.author
        let packet: SyncPacket = world.fabric.travelsInline(record)
            ? .inline(recordJSON: record.bytes)
            : .nudge(scopeWire: record.scope.wire, recordID: record.id.bytes, sender: from.bytes,
                     kind: record.kind.rawValue)
        return NotifyJudge.decide(packet, snapshot: snapshot, timeZone: calendar.timeZone,
                                  locale: Locale(identifier: "en_GB"))
    }

    /// An event's start as this phone's banners show it.
    func when(_ start: UInt64) -> String {
        NotifyJudge.when(start, timeZone: calendar.timeZone, locale: Locale(identifier: "en_GB"))
    }
}

import Foundation
import ComposableArchitecture
import SocialKernel
import SocialStore
import SocialNotify
import SocialPush

/// Public keys of people the app knows (record authors, scanned codes), handed to the live mesh so
/// it can check a sender's nudges before that sender has announced. The app target installs the
/// live value; everywhere else it does nothing.
public struct PeerKeys: Sendable {
    /// Learn these identities' 64-byte public keys.
    public var learn: @Sendable ([IdentityHash: Data]) -> Void

    public init(learn: @escaping @Sendable ([IdentityHash: Data]) -> Void) {
        self.learn = learn
    }

    public static let none = PeerKeys(learn: { _ in })
}

extension PeerKeys: DependencyKey {
    public static let liveValue = PeerKeys.none
    public static let testValue = PeerKeys.none
}

extension DependencyValues {
    public var peerKeys: PeerKeys {
        get { self[PeerKeys.self] }
        set { self[PeerKeys.self] = newValue }
    }
}

/// How a screen reads the bytes of a photo it shows. The blob store is installed on the app's
/// store, where a view cannot reach it; the app root hands it over here when it starts (`task`),
/// and every photo tile reads through this one shared reader. Before that it holds nothing.
public final class PhotoReader: Sendable {
    private let blobs = LockIsolated<BlobStore?>(nil)

    public init() {}

    /// Reads go to `store` from now on.
    public func install(_ store: BlobStore) {
        blobs.setValue(store)
    }

    /// The bytes of a held blob; nil when it is not held, or nothing is installed yet.
    public func data(_ id: BlobID) async -> Data? {
        guard let store = blobs.value else { return nil }
        return await store.data(id)
    }

    /// Records that a blob was shown at `now` (milliseconds since 1970): the cache drops the least
    /// recently shown first.
    public func shown(_ id: BlobID, at now: UInt64) async {
        guard let store = blobs.value else { return }
        await store.touch(id, now)
    }
}

extension PhotoReader: DependencyKey {
    /// One reader for the app: the root installs the store, the screens read.
    public static let liveValue = PhotoReader()
    public static var testValue: PhotoReader { PhotoReader() }
}

extension DependencyValues {
    public var photoReader: PhotoReader {
        get { self[PhotoReader.self] }
        set { self[PhotoReader.self] = newValue }
    }
}

/// The app root: onboarding until my profile record exists, then the four tabs and the one place
/// a profile opened from the feed, a post or the Me tab is presented.
///
/// Wiring (every child talks only to its parent):
/// - Launch: after my profile exists, every stored record is loaded once and handed to Friends and
///   Feed with its receipt time, then `SyncFeature.start`.
/// - Every child's `publish` goes to `SyncFeature.publish`; `SyncFeature`'s `stored` goes to
///   Friends and Feed (received now).
/// - Friends' `friendsChanged` goes to Sync and Groups, and sets the feed's readable scopes: my
///   Friends circle, each friend's, and each of my (accepted) groups.
/// - Groups: stored records, friends and names go in; its `publish` goes to Sync like the others;
///   its `groupsChanged` resets the readable scopes and the composer's audience menu and badges.
/// - Opening a profile (from the feed, a post, a group's member list) presents it (Friends opens
///   its own on its tab) and pulls that person's public log, and their Friends circle when I am in it.
/// - After launch and after anything that can change friends, circles, names, known keys or my
///   posts, the notification snapshot is rebuilt (`NotifySnapshotBuilder`) and written when it
///   differs from the last one written.
/// - Blocking (`docs/testing/block-scenarios.md`): the block list is loaded from the `BlockStore`
///   before the records, handed to the mesh decorator's `BlockedPeople` and to Friends, Feed and
///   Groups (which hide), and to the snapshot. Block (from any profile) unfriends a friend first;
///   Unblock comes from a profile or Me > Blocked people.
/// - Hidden words (`docs/testing/hidden-word-scenarios.md`): loaded with the blocks, and handed to
///   Feed and Groups (which hide) and to the snapshot, at launch and on every change.
@Reducer
public struct AppFeature {
    public enum Tab: String, CaseIterable, Equatable, Sendable {
        case feed, friends, groups, me
    }

    /// The full-screen photo viewer: one post's photos, and the one showing.
    public struct PhotoViewer: Equatable, Sendable {
        public var post: RecordID
        public var items: [MediaItem]
        public var index: Int

        public init(post: RecordID, items: [MediaItem], index: Int) {
            self.post = post
            self.items = items
            self.index = index
        }
    }

    @ObservableState
    public struct State: Equatable {
        public var me: IdentityHash
        /// nil until onboarding completes (or my profile record is found).
        public var displayName: String?
        /// Which photo blobs are held, being fetched or failed: what every photo tile reads.
        public var media = MediaFeature.State()
        /// The photo viewer, when a photo is open. Presented over everything else.
        public var viewer: PhotoViewer?
        public var tab: Tab = .feed
        /// True once the stored records were loaded and sync started.
        public var isLaunched = false
        /// True once Sync has loaded the stored rosters and memberships.
        var isBookLoaded = false
        /// Records for circles I published before that, oldest first; published when it happens.
        var awaitingBook: [RecordEnvelope] = []
        /// The mesh reports a connected relay (the Me tab's status line).
        public var isOnline = false
        public var sync: SyncFeature.State
        public var feed: FeedFeature.State
        public var friends: FriendsFeature.State
        public var groups: GroupsFeature.State
        /// Public keys of record authors and scanned contacts, for the notification snapshot.
        public var knownKeys: [IdentityHash: Data] = [:]
        /// The snapshot last handed to the writer; nil before the first.
        public var lastSnapshot: NotifySnapshot?
        /// The Me tab: my own profile.
        public var meProfile: ProfileFeature.State
        public var relays: RelaySettingsFeature.State
        /// The people I blocked (Me tab > Blocked people), loaded from the `BlockStore` at launch.
        public var blocked = BlockedFeature.State()
        /// The words I hide (Me tab > Hidden words), loaded from the `HiddenWordsStore` at launch.
        public var hiddenWords = HiddenWordsFeature.State()
        /// Push registration and the inbox drain (`PushRouting`); nil unless the app installs it.
        public var push: PushRouting.State? = nil
        @Presents public var onboarding: OnboardingFeature.State?
        /// A profile opened from the feed, a post, a comment or the Me tab, presented over the tabs.
        @Presents public var profile: ProfileFeature.State?
        /// Profiles opened from inside the presented one, deepest last.
        public var profilePath: StackState<ProfileFeature.State>

        public init(me: IdentityHash, myPublicKey: Data? = nil, displayName: String? = nil, tab: Tab = .feed,
                    onboarding: OnboardingFeature.State? = nil) {
            self.me = me
            self.displayName = displayName
            self.tab = tab
            self.onboarding = onboarding
            sync = SyncFeature.State(me: me)
            feed = FeedFeature.State(me: me)
            friends = FriendsFeature.State(me: me, myPublicKey: myPublicKey)
            var groups = GroupsFeature.State(me: me)
            groups.myContact = myPublicKey.flatMap { ContactID(publicKey: $0) }.flatMap { $0.identity == me ? $0 : nil }
            self.groups = groups
            meProfile = ProfileFeature.State(person: me, me: me, friends: [])
            relays = RelaySettingsFeature.State()
            profile = nil
            profilePath = StackState()
        }

        /// The circle scopes whose posts the feed shows: my Friends circle, each friend's, and each
        /// group I am in and have accepted (a pending group's posts are stored but not shown).
        public static func readableScopes(me: IdentityHash, friends: Set<IdentityHash>,
                                          groups: [Circle] = []) -> Set<SocialKernel.Scope> {
            Set(friends.union([me]).map { .circle(FriendsCircle.id(of: $0)) })
                .union(groups.map { .circle($0.id) })
        }

        /// The readable scopes for the current friends and groups.
        var readableScopes: Set<SocialKernel.Scope> {
            Self.readableScopes(me: me, friends: friends.book.friends, groups: Array(groups.groups))
        }

        /// What the notification extension needs, from what this state holds now.
        public var notifySnapshot: NotifySnapshot {
            NotifySnapshotBuilder.build(
                me: me,
                friends: friends.book.friends,
                blocked: blocked.people,
                requesters: friends.book.incoming,
                people: friends.people,
                book: sync.book,
                hidden: Set(groups.pending.ids).union(groups.left),
                myPosts: feed.items.filter { $0.author == me }.map(\.id),
                keys: knownKeys,
                feedItems: Array(feed.items),
                hiddenWords: hiddenWords.words)
        }
    }

    public enum Action {
        case task
        case tabSelected(Tab)
        case onboarding(PresentationAction<OnboardingFeature.Action>)
        /// The result of `task`'s profile lookup: my latest profile, or nil when I have none.
        case profileLoaded(ProfileBody?)
        /// Every block, read once at launch before the records (so nothing from a blocked person
        /// is shown, served or accepted, even for a moment).
        case blocksLoaded([BlockedPerson])
        /// Every stored record, read once at launch.
        case recordsLoaded([StoredRecord])
        /// The mesh's connection state changed (sent by the app's runtime).
        case connectionChanged(Bool)
        /// Present `person`'s profile (from the feed, a post or a comment).
        case openProfile(IdentityHash)
        case sync(SyncFeature.Action)
        case feed(FeedFeature.Action)
        case friends(FriendsFeature.Action)
        case groups(GroupsFeature.Action)
        case meProfile(ProfileFeature.Action)
        case relays(RelaySettingsFeature.Action)
        case blocked(BlockedFeature.Action)
        case hiddenWords(HiddenWordsFeature.Action)
        case push(PushRouting.Action)
        case profile(PresentationAction<ProfileFeature.Action>)
        case profilePath(StackActionOf<ProfileFeature>)
        case media(MediaFeature.Action)
        /// A photo was tapped on a screen with no photo action of its own (the group page): open
        /// the viewer on that post at that photo. Feed, profile and post pages send their own
        /// `photoTapped`, which arrives here as a delegate and does the same.
        case photoTapped(RecordID, index: Int)
        /// The photo posts on screen on the open group page (any order).
        case groupPostsVisible([RecordID])
        /// The viewer settled on another of the post's photos.
        case viewerPaged(Int)
        case viewerClosed
        /// "Try Again" on the notice that something I did was not saved.
        case unsavedRetryTapped
        /// "Discard" (or "Not Now") on it.
        case unsavedLetGoTapped
    }

    @Dependency(\.recordStore) var recordStore
    @Dependency(\.meshClient) var mesh
    @Dependency(\.peerKeys) var peerKeys
    @Dependency(\.date.now) var now
    @Dependency(\.groupAcceptances) var groupAcceptances
    @Dependency(\.notifySnapshotWriter) var notifySnapshotWriter
    @Dependency(\.blockStore) var blockStore
    @Dependency(\.blockedPeople) var blockedPeople
    @Dependency(\.hiddenWordsStore) var hiddenWordsStore
    @Dependency(\.spreadLimits) var spreadLimits
    @Dependency(\.mediaLimits) var mediaLimits
    @Dependency(\.blobStore) var blobStore
    @Dependency(\.photoReader) var photoReader

    public init() {}

    /// The open group page says "N members known" while that public group's member list is still
    /// being paged (`SyncFeature.State.pagingUnfinished`).
    static func showPagingOnGroupPage(_ state: inout State) {
        guard let id = state.groups.detail?.circle.id else { return }
        let done = !state.sync.pagingUnfinished.contains(id)
        if state.groups.detail?.memberPagingDone != done { state.groups.detail?.memberPagingDone = done }
    }

    public var body: some ReducerOf<Self> {
        ComposableArchitecture.Scope(state: \.sync, action: \.sync) { SyncFeature() }
        ComposableArchitecture.Scope(state: \.feed, action: \.feed) { FeedFeature() }
        ComposableArchitecture.Scope(state: \.friends, action: \.friends) { FriendsFeature() }
        ComposableArchitecture.Scope(state: \.groups, action: \.groups) { GroupsFeature() }
        ComposableArchitecture.Scope(state: \.meProfile, action: \.meProfile) { ProfileFeature() }
        ComposableArchitecture.Scope(state: \.relays, action: \.relays) { RelaySettingsFeature() }
        ComposableArchitecture.Scope(state: \.blocked, action: \.blocked) { BlockedFeature() }
        ComposableArchitecture.Scope(state: \.hiddenWords, action: \.hiddenWords) { HiddenWordsFeature() }
        ComposableArchitecture.Scope(state: \.media, action: \.media) { MediaFeature() }
        Reduce { state, action in
            let effect = reduceRoot(&state, action)
            Self.showPagingOnGroupPage(&state)
            Self.closeViewerIfGone(&state)
            guard Self.mayChangeSnapshot(action) else { return effect }
            return .merge(effect, writeSnapshot(&state))
        }
        .ifLet(\.$onboarding, action: \.onboarding) {
            OnboardingFeature()
        }
        .ifLet(\.$profile, action: \.profile) {
            ProfileFeature()
        }
        .forEach(\.profilePath, action: \.profilePath) {
            ProfileFeature()
        }
        Reduce { state, action in
            pushForwarding(&state, action)
        }
        .ifLet(\.push, action: \.push) {
            PushRouting()
        }
    }

    // MARK: - Root

    private func reduceRoot(_ state: inout State, _ action: Action) -> Effect<Action> {
        switch action {
        case .task:
            // The screens read photo bytes from the blob store this store was given (synchronously,
            // so the first tile drawn can already read; the same pattern as `blockedPeople.set`).
            photoReader.install(blobStore)
            let me = state.me
            return .run { [recordStore] send in
                let profile = try await Self.latestProfile(of: me, in: recordStore)
                await send(.profileLoaded(profile))
            } catch: { _, _ in
                // An unreadable store is not "no profile": stay as we are rather than
                // asking for a name that may already be on record.
            }

        case let .profileLoaded(profile):
            if let profile {
                state.displayName = profile.displayName
                state.onboarding = nil
                return launch(&state)
            } else if state.displayName == nil {
                state.onboarding = OnboardingFeature.State(me: state.me)
            }
            return .none

        case let .onboarding(.presented(.delegate(.completed(name)))):
            state.displayName = name
            state.onboarding = nil
            return launch(&state)

        case .onboarding:
            return .none

        case let .blocksLoaded(rows):
            state.blocked.rows = rows
            // The hidden words too, so nothing they hide shows even for a moment.
            state.hiddenWords.words = hiddenWordsStore.load()
            return .merge(applyBlocked(&state), applyHiddenWords(&state))

        case let .recordsLoaded(stored):
            let envelopes = stored.map(\.envelope)
            let received = stored.map { ReceivedRecord($0.envelope, receivedAt: $0.receivedAt) }
            let keys = learnKeys(envelopes, &state)
            let friendsEffect = run(FriendsFeature(), &state.friends, .recordsStored(envelopes), Action.friends)
            let feedEffect = run(FeedFeature(), &state.feed, .recordsStored(received), Action.feed)
            // Groups: what I accepted on this device, then my friends, names and every group record.
            state.groups.accepted = groupAcceptances.load()
            state.groups.declined = groupAcceptances.loadMarks().declined
            let groupsFriends = run(GroupsFeature(), &state.groups, .friendsChanged(state.friends.book.friends), Action.groups)
            let groupsPeople = run(GroupsFeature(), &state.groups, .peopleChanged(state.friends.people), Action.groups)
            let groupsEffect = run(GroupsFeature(), &state.groups, .recordsStored(received), Action.groups)
            // The feed reads my friends' circles and my groups from the start, whether or not a fold
            // reports a change.
            let readable = run(FeedFeature(), &state.feed, .readableChanged(state.readableScopes), Action.feed)
            let names = run(FeedFeature(), &state.feed, .groupsChanged(Array(state.groups.groups)), Action.feed)
            let friendsToSync = run(SyncFeature(), &state.sync, .friendsChanged(state.friends.book.friends), Action.sync)
            refreshProfiles(&state)
            return .merge(
                keys, friendsEffect, feedEffect, groupsFriends, groupsPeople, groupsEffect, readable, names,
                friendsToSync,
                // Media loads what it holds and starts serving photos as sync starts.
                tellMedia(.start),
                run(SyncFeature(), &state.sync, .start, Action.sync),
                announce(state.displayName)
            )

        case let .connectionChanged(online):
            state.isOnline = online
            return .none

        case let .tabSelected(tab):
            state.tab = tab
            return .none

        case let .openProfile(person):
            return present(person, &state)

        // MARK: Sync

        case .sync(.bookLoaded):
            // The book is loaded: catch up on every scope I can read from whoever is reachable, and
            // resume the public-group joins the last run left waiting (now that the sync layer
            // knows every charter it holds, a join it would accept is not refused). First, what I
            // published for a circle before the book was there.
            state.isBookLoaded = true
            let waiting = state.awaitingBook
            state.awaitingBook = []
            let published = waiting.reduce(Effect<Action>.none) { $0.concatenate(with: publish($1, &state)) }
            let catchUp = run(SyncFeature(), &state.sync, .catchUp, Action.sync)
            let joins = run(GroupsFeature(), &state.groups, .joiningRestored(groupAcceptances.loadMarks().joining),
                            Action.groups)
            refreshProfiles(&state)
            return .merge(published, catchUp, joins)

        case let .sync(.mesh(.peerReachable(peer))):
            // A join waiting on this person pulls again; a photo that failed is asked for again.
            return .merge(
                run(GroupsFeature(), &state.groups, .peerReachable(peer), Action.groups),
                tellMedia(.peerReachable(peer)))

        case .sync(.mesh(.transportOnline)):
            return tellMedia(.transportOnline)

        case let .sync(.delegate(.membershipChanged(id))):
            // A public group I am in grew past the large limit while the app runs: start the
            // reconcile timer (launch and reconnecting start it only for groups large by then).
            guard !state.sync.reconcileTimerRunning, state.sync.book.isParticipant(state.me, in: id),
                  SyncFeature.isLargeOpen(.circle(id), book: state.sync.book, limits: spreadLimits)
            else { return .none }
            return run(SyncFeature(), &state.sync, .reconcile, Action.sync)

        case let .sync(.delegate(.stored(records))):
            let receivedAt = UInt64(max(0, now.timeIntervalSince1970 * 1000))
            let received = records.map { ReceivedRecord($0, receivedAt: receivedAt) }
            let keys = learnKeys(records, &state)
            let friendsEffect = run(FriendsFeature(), &state.friends, .recordsStored(records), Action.friends)
            let feedEffect = run(FeedFeature(), &state.feed, .recordsStored(received), Action.feed)
            var groupsPeople = Effect<Action>.none
            if state.groups.people != state.friends.people {
                groupsPeople = run(GroupsFeature(), &state.groups, .peopleChanged(state.friends.people), Action.groups)
            }
            let groupsEffect = run(GroupsFeature(), &state.groups, .recordsStored(received), Action.groups)
            let name = state.friends.people.profile(of: state.me)?.displayName
            var nameEffect = Effect<Action>.none
            if let name, name != state.displayName {
                state.displayName = name
                nameEffect = announce(name)
            }
            refreshProfiles(&state)
            // A photo post taken back: its photos go too.
            let retracted = Effect<Action>.merge(
                retractedPhotoPosts(in: records, state).map { tellMedia(.retracted($0)) })
            return .merge(keys, friendsEffect, feedEffect, groupsPeople, groupsEffect, nameEffect, retracted)

        case let .sync(.delegate(.thumbsArrived(blobs))):
            // Thumbnails that came with a pull: media checks and keeps them.
            return tellMedia(.thumbsArrived(blobs))

        case let .sync(.delegate(.postStored(post, from: source))):
            return tellMedia(.postStored(post, from: source))

        case let .sync(.delegate(.photoPostSeeded(post))):
            // One of the first holders of a photo post in a large public group: media fetches its
            // screen size too.
            return tellMedia(.postSeeded(post))

        case .sync:
            return .none

        // MARK: Feed

        case let .feed(.delegate(delegate)):
            switch delegate {
            case let .publish(envelope):
                refreshProfiles(&state)
                return publish(envelope, &state)
            case .catchUp:
                return run(SyncFeature(), &state.sync, .catchUp, Action.sync)
            case let .openProfile(person):
                return present(person, &state)
            case let .postsVisible(posts):
                return tellMedia(.postsVisible(posts))
            case let .openPhoto(post, index):
                return openPhoto(post, index: index, &state)
            }

        case .feed:
            return .none

        // MARK: Friends

        case let .friends(.delegate(delegate)):
            switch delegate {
            case let .publish(envelope):
                refreshProfiles(&state)
                return publish(envelope, &state)
            case let .friendsChanged(friends):
                let added = friends.subtracting(state.sync.friends)
                let toSync = run(SyncFeature(), &state.sync, .friendsChanged(friends), Action.sync)
                let toGroups = run(GroupsFeature(), &state.groups, .friendsChanged(friends), Action.groups)
                let readable = run(FeedFeature(), &state.feed,
                                   .readableChanged(State.readableScopes(me: state.me, friends: friends,
                                                                         groups: Array(state.groups.groups))),
                                   Action.feed)
                refreshProfiles(&state)
                // A new friend: fetch what they already posted in public.
                let pulls: [Effect<Action>] = added.sorted().map {
                    run(SyncFeature(), &state.sync, .pullScope(.publicLog($0), from: $0), Action.sync)
                }
                return .merge([toSync, toGroups, readable] + pulls)
            case let .contactLearned(contact):
                state.knownKeys[contact.identity] = contact.publicKey
                return .run { [mesh, peerKeys] _ in
                    peerKeys.learn([contact.identity: contact.publicKey])
                    await mesh.requestPath(contact.identity)
                }
            case let .groupLinkScanned(link):
                // The code's member is who the join fetches from: learn their key as for a
                // contact code, then show the invitation on the Groups tab.
                let contact = link.via
                state.knownKeys[contact.identity] = contact.publicKey
                state.tab = .groups
                let invitation = run(GroupsFeature(), &state.groups, .linkScanned(link), Action.groups)
                return .merge(invitation, .run { [mesh, peerKeys] _ in
                    peerKeys.learn([contact.identity: contact.publicKey])
                    await mesh.requestPath(contact.identity)
                })
            }

        case let .friends(.openProfile(person)),
             let .friends(.path(.element(id: _, action: .delegate(.openProfile(person))))):
            // FriendsFeature pushed it on its own stack; fill the timeline and fetch.
            refreshProfiles(&state)
            return pullsForProfile(of: person, &state)

        case let .friends(.path(.element(id: _, action: .delegate(.block(person))))):
            return block(person, &state)

        case let .friends(.path(.element(id: _, action: .delegate(.unblock(person))))):
            return unblock(person, &state)

        case let .friends(.path(.element(id: _, action: .delegate(.joinGroup(pointer, via))))):
            return joinGroup(pointer, via: via, &state)

        case let .friends(.path(.element(id: _, action: .delegate(.postsVisible(posts))))):
            return tellMedia(.postsVisible(posts))

        case let .friends(.path(.element(id: _, action: .delegate(.openPhoto(post, index))))):
            return openPhoto(post, index: index, &state)

        case .friends:
            return .none

        // MARK: Groups

        case let .groups(.delegate(delegate)):
            switch delegate {
            case let .publish(envelope):
                refreshProfiles(&state)
                return publish(envelope, &state)
            case let .joinStarted(id):
                refreshProfiles(&state)
                return run(SyncFeature(), &state.sync, .joinStarted(id), Action.sync)
            case let .pull(scope, from: server):
                return run(SyncFeature(), &state.sync, .pullScope(scope, from: server), Action.sync)
            case let .bansChanged(bans):
                return run(FeedFeature(), &state.feed, .bannedChanged(bans), Action.feed)
            case let .groupsChanged(groups):
                // My groups (accepted, not left) are what the feed reads and the composer offers.
                let readable = run(FeedFeature(), &state.feed,
                                   .readableChanged(State.readableScopes(me: state.me, friends: state.friends.book.friends,
                                                                         groups: groups)),
                                   Action.feed)
                let names = run(FeedFeature(), &state.feed, .groupsChanged(groups), Action.feed)
                refreshProfiles(&state)
                return .merge(readable, names)
            case let .openProfile(person):
                return present(person, &state)
            }

        // The post open on a group page: its photo actions are read here, where they are sent,
        // because the group features in between pass on only what they know.
        case let .groups(.detail(.presented(.post(.presented(.delegate(.postsVisible(posts))))))):
            return tellMedia(.postsVisible(posts))

        case let .groups(.detail(.presented(.post(.presented(.delegate(.openPhoto(post, index))))))):
            return openPhoto(post, index: index, &state)

        case .groups:
            return .none

        // MARK: Photos

        case .media:
            return .none

        case let .photoTapped(post, index):
            return openPhoto(post, index: index, &state)

        case let .groupPostsVisible(visible):
            guard let items = state.groups.detail?.items else { return .none }
            let posts = FeedFold.photoPosts(visible: Set(visible), in: Array(items),
                                            prefetchBelow: mediaLimits.prefetchBelow)
            return posts.isEmpty ? .none : tellMedia(.postsVisible(posts))

        case let .viewerPaged(index):
            guard let viewer = state.viewer, viewer.items.indices.contains(index), index != viewer.index else {
                return .none
            }
            state.viewer?.index = index
            return tellMedia(.photoOpened(viewer.post, index: index))

        case .viewerClosed:
            state.viewer = nil
            return .none

        // MARK: What could not be saved

        case .unsavedRetryTapped:
            return run(SyncFeature(), &state.sync, .retryUnsaved, Action.sync)

        case .unsavedLetGoTapped:
            let records = state.unsavedRecords
            if state.sync.bookLoadFailed { state.awaitingBook = [] }
            let dropped = run(SyncFeature(), &state.sync, .dropUnsaved, Action.sync)
            let ids = Set(records.map(\.id))
            state.feed.drop(ids)
            state.groups.drop(ids)
            refreshProfiles(&state)
            // A photo post's photos were stored before the post: they go too.
            let photos = records.filter(SyncFeature.hasPhotos).map { tellMedia(.retracted($0.id)) }
            return .merge([dropped] + photos)

        // MARK: Profiles

        case let .meProfile(.delegate(delegate)):
            return profileDelegate(delegate, &state)

        case .meProfile:
            return .none

        case let .profile(.presented(.delegate(delegate))):
            return profileDelegate(delegate, &state)

        case .profile(.dismiss):
            state.profilePath = StackState()
            return .none

        case .profile:
            return .none

        case let .profilePath(.element(id: _, action: .delegate(delegate))):
            return profileDelegate(delegate, &state)

        case .profilePath:
            return .none

        case .relays:
            return .none

        case let .blocked(.delegate(.unblock(person))):
            return unblock(person, &state)

        case .blocked:
            return .none

        case .hiddenWords(.delegate(.changed)):
            hiddenWordsStore.save(state.hiddenWords.words)
            return applyHiddenWords(&state)

        case .hiddenWords:
            return .none

        case .push:
            return .none
        }
    }

    // MARK: - Blocking

    /// Blocks `person`: a friend is unfriended first (the unfriend and my new Friends roster still
    /// reach them; see `MeshClient.blocking`), then the block is applied everywhere at once and
    /// stored. Never me; a second block changes nothing.
    private func block(_ person: IdentityHash, _ state: inout State) -> Effect<Action> {
        guard person != state.me, !state.blocked.contains(person) else { return .none }
        var effects: [Effect<Action>] = []
        if state.friends.book.status(of: person) == .friends {
            effects.append(run(FriendsFeature(), &state.friends, .unfriend(person), Action.friends))
        }
        let at = UInt64(max(0, now.timeIntervalSince1970 * 1000))
        state.blocked.rows.insert(BlockedPerson(person: person, blockedAt: at), at: 0)
        effects.append(applyBlocked(&state))
        effects.append(.run { [blockStore] _ in try await blockStore.block(person, at) })
        effects.append(tellMedia(.blocked(person)))
        return .merge(effects)
    }

    // MARK: - Photos

    /// Hands `action` to `MediaFeature`, as an action of its own so the app target (and a test)
    /// can see what media was told.
    private func tellMedia(_ action: MediaFeature.Action) -> Effect<Action> {
        .send(.media(action))
    }

    /// The photos of a post some screen is showing: from the feed (which every profile timeline is
    /// cut from), else from the open group page. nil when no screen shows the post.
    private static func photos(of post: RecordID, _ state: State) -> [MediaItem]? {
        state.feed.items[id: post]?.media ?? state.groups.detail?.items[id: post]?.media
    }

    /// Opens the viewer on `post` at photo `index` and asks media for that photo's full size.
    /// Nothing for a post no screen shows or a photo it does not have.
    private func openPhoto(_ post: RecordID, index: Int, _ state: inout State) -> Effect<Action> {
        guard let items = Self.photos(of: post, state), items.indices.contains(index) else { return .none }
        state.viewer = PhotoViewer(post: post, items: items, index: index)
        return tellMedia(.photoOpened(post, index: index))
    }

    /// The viewer closes when its post leaves every screen (retracted, its author blocked, its
    /// group left).
    static func closeViewerIfGone(_ state: inout State) {
        guard let viewer = state.viewer, photos(of: viewer.post, state) == nil else { return }
        state.viewer = nil
    }

    /// The posts with photos that `records` retract: each retract by the post's own author, in the
    /// post's scope (the rule the fold applies), of a post I hold.
    private func retractedPhotoPosts(in records: [RecordEnvelope], _ state: State) -> [RecordID] {
        var posts: [RecordID] = []
        for record in records where record.kind == .retract {
            guard let target = record.decode(RetractBody.self)?.body.target,
                  let post = state.feed.records[target]?.envelope,
                  post.kind == .post, post.author == record.author, post.scope == record.scope,
                  let body = post.decode(PostBody.self)?.body, !body.media.isEmpty,
                  !posts.contains(target)
            else { continue }
            posts.append(target)
        }
        return posts
    }

    /// Unblocks `person`: what was hidden shows again. Friendship is not restored.
    private func unblock(_ person: IdentityHash, _ state: inout State) -> Effect<Action> {
        guard state.blocked.contains(person) else { return .none }
        state.blocked.rows.removeAll { $0.person == person }
        return .merge(
            applyBlocked(&state),
            .run { [blockStore] _ in try await blockStore.unblock(person) })
    }

    /// Hands the current block list to the mesh decorator (synchronously, so the next packet sees
    /// it) and to every feature that hides or refuses, then refreshes the open profiles.
    private func applyBlocked(_ state: inout State) -> Effect<Action> {
        let people = state.blocked.people
        blockedPeople.set(people)
        let friends = run(FriendsFeature(), &state.friends, .blockedChanged(people), Action.friends)
        let feed = run(FeedFeature(), &state.feed, .blockedChanged(people), Action.feed)
        let groups = run(GroupsFeature(), &state.groups, .blockedChanged(people), Action.groups)
        refreshProfiles(&state)
        return .merge(friends, feed, groups)
    }

    /// Hands the hidden words to the features that hide, then refreshes the open profiles.
    private func applyHiddenWords(_ state: inout State) -> Effect<Action> {
        let words = state.hiddenWords.words
        let feed = run(FeedFeature(), &state.feed, .hiddenWordsChanged(words), Action.feed)
        let groups = run(GroupsFeature(), &state.groups, .hiddenWordsChanged(words), Action.groups)
        refreshProfiles(&state)
        return .merge(feed, groups)
    }

    // MARK: - Routing helpers

    /// Runs `reducer` on a child's state now, so the parent sees the result in this same pass.
    private func run<R: Reducer>(
        _ reducer: R, _ childState: inout R.State, _ action: R.Action,
        _ embed: @escaping @Sendable (R.Action) -> Action
    ) -> Effect<Action> {
        reducer.reduce(into: &childState, action: action).map(embed)
    }

    /// Loads every stored record once (after my profile exists).
    private func launch(_ state: inout State) -> Effect<Action> {
        guard !state.isLaunched else { return .none }
        state.isLaunched = true
        return .run { [recordStore, blockStore] send in
            // Blocks first: sync starts after the records load, and must start already blocking.
            // An unreadable block list loads as empty (nothing blocked) rather than stopping launch.
            let blocks = (try? await blockStore.all()) ?? []
            await send(.blocksLoaded(blocks))
            let stored = (try? await recordStore.allReceived(RecordKind.allCases)) ?? []
            await send(.recordsLoaded(stored))
        }
    }

    /// Stores and sends a record I signed. Before the first one in my Friends circle, the circle's
    /// roster: without it Sync refuses the record, and a post the feed already shows is never
    /// stored (with no friends yet, nothing else has written the roster).
    ///
    /// Until the stored rosters are loaded at launch, a record for any circle waits: Sync would
    /// refuse it, and a roster written now could stand in for the real one not yet read.
    private func publish(_ envelope: RecordEnvelope, _ state: inout State) -> Effect<Action> {
        if !state.isBookLoaded, case .circle = envelope.scope {
            state.awaitingBook.append(envelope)
            return .none
        }
        var roster: Effect<Action> = .none
        if envelope.author == state.me, envelope.kind != .roster,
           envelope.scope == .circle(state.friends.friendsCircleID),
           let first = FriendsFeature().firstRoster(&state.friends) {
            roster = run(SyncFeature(), &state.sync, .publish(first), Action.sync)
        }
        return roster.concatenate(with: run(SyncFeature(), &state.sync, .publish(envelope), Action.sync))
    }

    private func announce(_ name: String?) -> Effect<Action> {
        guard let name else { return .none }
        return .run { [mesh] _ in await mesh.announce(name) }
    }

    /// A delegate from any profile screen other than the Friends tab's own stack.
    private func profileDelegate(_ delegate: ProfileFeature.Action.Delegate, _ state: inout State) -> Effect<Action> {
        switch delegate {
        case let .publish(envelope):
            // My edited profile: show the new name at once, tell the mesh, store and send it.
            let friends = run(FriendsFeature(), &state.friends, .recordsStored([envelope]), Action.friends)
            if let name = envelope.decode(ProfileBody.self)?.body.displayName, envelope.author == state.me {
                state.displayName = name
            }
            let feed = run(FeedFeature(), &state.feed, .peopleChanged(state.friends.people), Action.feed)
            let groups = run(GroupsFeature(), &state.groups, .peopleChanged(state.friends.people), Action.groups)
            refreshProfiles(&state)
            return .merge(friends, feed, groups, publish(envelope, &state), announce(state.displayName))
        case let .sendRequest(person):
            let effect = run(FriendsFeature(), &state.friends, .sendRequest(.identity(person)), Action.friends)
            refreshProfiles(&state)
            return effect
        case let .accept(person):
            let effect = run(FriendsFeature(), &state.friends, .accept(person), Action.friends)
            refreshProfiles(&state)
            return effect
        case let .unfriend(person):
            let effect = run(FriendsFeature(), &state.friends, .unfriend(person), Action.friends)
            refreshProfiles(&state)
            return effect
        case let .openProfile(person):
            return present(person, &state)
        case let .block(person):
            return block(person, &state)
        case let .unblock(person):
            return unblock(person, &state)
        case let .joinGroup(pointer, via):
            return joinGroup(pointer, via: via, &state)
        case let .postsVisible(posts):
            return tellMedia(.postsVisible(posts))
        case let .openPhoto(post, index):
            return openPhoto(post, index: index, &state)
        }
    }

    /// Join on a profile's group card: the Groups tab carries it out (and refuses what it must).
    private func joinGroup(_ pointer: GroupPointer, via: IdentityHash, _ state: inout State) -> Effect<Action> {
        let effect = run(GroupsFeature(), &state.groups, .joinTapped(pointer, via: via), Action.groups)
        refreshProfiles(&state)
        return effect
    }

    /// Presents `person`'s profile: pushed inside an already presented profile, else presented.
    /// My own goes to the Me tab.
    private func present(_ person: IdentityHash, _ state: inout State) -> Effect<Action> {
        if person == state.me {
            state.profile = nil
            state.profilePath = StackState()
            state.tab = .me
            return .none
        }
        var profile = state.friends.profileState(of: person)
        profile.timeline = profile.isBlocked ? [] : timeline(of: person, state)
        groupCards(&profile, state)
        if state.profile == nil {
            state.profile = profile
        } else {
            state.profilePath.append(profile)
        }
        return pullsForProfile(of: person, &state)
    }

    /// Opening a profile fetches that person's public log, and their Friends circle if I am in it.
    /// Nothing for someone I blocked: the screen shows none of it, and no one else is asked for it.
    private func pullsForProfile(of person: IdentityHash, _ state: inout State) -> Effect<Action> {
        guard person != state.me, !state.blocked.contains(person) else { return .none }
        var effects = [run(SyncFeature(), &state.sync, .pullScope(.publicLog(person), from: person), Action.sync)]
        let circle = FriendsCircle.id(of: person)
        if state.sync.book.circles[circle]?.members.contains(state.me) == true {
            effects.append(run(SyncFeature(), &state.sync, .pullScope(.circle(circle), from: person), Action.sync))
        }
        return .merge(effects)
    }

    private func timeline(of person: IdentityHash, _ state: State) -> [FeedItem] {
        FeedFold.timeline(of: person, in: Array(state.feed.items))
    }

    /// Keeps every open profile (Me tab, presented, pushed, and the Friends tab's stack) in step
    /// with the friend book, names, rosters and the feed.
    private func refreshProfiles(_ state: inout State) {
        func refreshed(_ profile: inout ProfileFeature.State, _ state: State) {
            let fresh = state.friends.profileState(of: profile.person)
            profile.refresh(profile: fresh.profile, profileIssuedAt: fresh.profileIssuedAt,
                            status: fresh.status, friends: fresh.friends, people: fresh.people,
                            isBlocked: fresh.isBlocked)
            profile.timeline = profile.isBlocked ? [] : timeline(of: profile.person, state)
            groupCards(&profile, state)
        }
        state.blocked.names = state.friends.people
        var mine = state.meProfile
        refreshed(&mine, state)
        state.meProfile = mine
        if var profile = state.profile {
            refreshed(&profile, state)
            state.profile = profile
        }
        for id in state.profilePath.ids {
            guard var profile = state.profilePath[id: id] else { continue }
            refreshed(&profile, state)
            state.profilePath[id: id] = profile
        }
        for id in state.friends.path.ids {
            guard let person = state.friends.path[id: id]?.person else { continue }
            let items = state.blocked.contains(person) ? [] : timeline(of: person, state)
            state.friends.path[id: id]?.timeline = items
            if var profile = state.friends.path[id: id] {
                groupCards(&profile, state)
                state.friends.path[id: id] = profile
            }
        }
    }

    /// A profile's group cards (none for someone I blocked) and which of them I am in or joining.
    private func groupCards(_ profile: inout ProfileFeature.State, _ state: State) {
        let blocked = state.blocked.contains(profile.person) && profile.person != state.me
        let cards = blocked ? [] : state.groups.cards.pointers(of: profile.person)
        if profile.groupCards != cards { profile.groupCards = cards }
        let joined = Set(state.groups.groups.ids)
        if profile.joinedGroups != joined { profile.joinedGroups = joined }
        let joining = Set(state.groups.joining.keys)
        if profile.joiningGroups != joining { profile.joiningGroups = joining }
    }

    /// Hands the mesh the public key of every author not seen before, and keeps them for the
    /// notification snapshot.
    private func learnKeys(_ records: [RecordEnvelope], _ state: inout State) -> Effect<Action> {
        var keys: [IdentityHash: Data] = [:]
        let decoder = JSONDecoder()
        for record in records where keys[record.author] == nil && state.knownKeys[record.author] == nil {
            if let header = try? decoder.decode(SignedRecord<JSONValue>.self, from: record.bytes) {
                keys[record.author] = header.authorPublicKey
            }
        }
        guard !keys.isEmpty else { return .none }
        state.knownKeys.merge(keys) { _, new in new }
        return .run { [peerKeys, keys] _ in peerKeys.learn(keys) }
    }

    // MARK: - Notification snapshot

    /// Actions after which friends, circles, names, known keys or my posts may have changed.
    static func mayChangeSnapshot(_ action: Action) -> Bool {
        switch action {
        case .recordsLoaded, .sync(.bookLoaded), .sync(.delegate(.stored)),
             .feed(.delegate(.publish)), .friends(.delegate), .groups(.delegate),
             .groups(.acceptTapped), .groups(.declineTapped),
             .meProfile(.delegate), .profile(.presented(.delegate)), .profilePath(.element(id: _, action: .delegate)),
             .blocksLoaded, .blocked(.delegate), .hiddenWords(.delegate), .unsavedLetGoTapped, .friends(.path(.element(id: _, action: .delegate))):
            return true
        default:
            return false
        }
    }

    /// Writes the snapshot if launched and it differs from the last one written.
    private func writeSnapshot(_ state: inout State) -> Effect<Action> {
        guard state.isLaunched else { return .none }
        let snapshot = state.notifySnapshot
        guard snapshot != state.lastSnapshot else { return .none }
        state.lastSnapshot = snapshot
        return .run { [notifySnapshotWriter] _ in await notifySnapshotWriter.write(snapshot) }
    }

    /// My newest verified `profile` record in my public log, by `issuedAt`.
    static func latestProfile(of me: IdentityHash, in store: RecordStore) async throws -> ProfileBody? {
        let records = try await store.records(.publicLog(me))
        return records
            .filter { $0.kind == .profile && $0.author == me }
            .reversed()
            .lazy
            .compactMap { $0.decode(ProfileBody.self)?.body }
            .first
    }
}
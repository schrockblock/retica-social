import Foundation
import ComposableArchitecture
import SocialKernel
import SocialStore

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

/// The app root: onboarding until my profile record exists, then the four tabs and the one place
/// a profile opened from the feed, a post or the Me tab is presented.
///
/// Wiring (every child talks only to its parent):
/// - Launch: after my profile exists, every stored record is loaded once and handed to Friends and
///   Feed with its receipt time, then `SyncFeature.start`.
/// - Every child's `publish` goes to `SyncFeature.publish`; `SyncFeature`'s `stored` goes to
///   Friends and Feed (received now).
/// - Friends' `friendsChanged` goes to Sync, and sets the feed's readable scopes: my Friends circle
///   and each friend's.
/// - Opening a profile presents it (Friends opens its own on its tab) and pulls that person's
///   public log, and their Friends circle when I am in it.
@Reducer
public struct AppFeature {
    public enum Tab: String, CaseIterable, Equatable, Sendable {
        case feed, friends, groups, me
    }

    @ObservableState
    public struct State: Equatable {
        public var me: IdentityHash
        /// nil until onboarding completes (or my profile record is found).
        public var displayName: String?
        public var tab: Tab = .feed
        /// True once the stored records were loaded and sync started.
        public var isLaunched = false
        /// The mesh reports a connected relay (the Me tab's status line).
        public var isOnline = false
        public var sync: SyncFeature.State
        public var feed: FeedFeature.State
        public var friends: FriendsFeature.State
        /// The Me tab: my own profile.
        public var meProfile: ProfileFeature.State
        public var relays: RelaySettingsFeature.State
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
            meProfile = ProfileFeature.State(person: me, me: me, friends: [])
            relays = RelaySettingsFeature.State()
            profile = nil
            profilePath = StackState()
        }

        /// The circle scopes whose posts the feed shows: my Friends circle and each friend's.
        public static func readableScopes(me: IdentityHash, friends: Set<IdentityHash>) -> Set<SocialKernel.Scope> {
            Set(friends.union([me]).map { .circle(FriendsCircle.id(of: $0)) })
        }
    }

    public enum Action {
        case task
        case tabSelected(Tab)
        case onboarding(PresentationAction<OnboardingFeature.Action>)
        /// The result of `task`'s profile lookup: my latest profile, or nil when I have none.
        case profileLoaded(ProfileBody?)
        /// Every stored record, read once at launch.
        case recordsLoaded([StoredRecord])
        /// The mesh's connection state changed (sent by the app's runtime).
        case connectionChanged(Bool)
        /// Present `person`'s profile (from the feed, a post or a comment).
        case openProfile(IdentityHash)
        case sync(SyncFeature.Action)
        case feed(FeedFeature.Action)
        case friends(FriendsFeature.Action)
        case meProfile(ProfileFeature.Action)
        case relays(RelaySettingsFeature.Action)
        case profile(PresentationAction<ProfileFeature.Action>)
        case profilePath(StackActionOf<ProfileFeature>)
    }

    @Dependency(\.recordStore) var recordStore
    @Dependency(\.meshClient) var mesh
    @Dependency(\.peerKeys) var peerKeys
    @Dependency(\.date.now) var now

    public init() {}

    public var body: some ReducerOf<Self> {
        ComposableArchitecture.Scope(state: \.sync, action: \.sync) { SyncFeature() }
        ComposableArchitecture.Scope(state: \.feed, action: \.feed) { FeedFeature() }
        ComposableArchitecture.Scope(state: \.friends, action: \.friends) { FriendsFeature() }
        ComposableArchitecture.Scope(state: \.meProfile, action: \.meProfile) { ProfileFeature() }
        ComposableArchitecture.Scope(state: \.relays, action: \.relays) { RelaySettingsFeature() }
        Reduce { state, action in
            reduceRoot(&state, action)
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
    }

    // MARK: - Root

    private func reduceRoot(_ state: inout State, _ action: Action) -> Effect<Action> {
        switch action {
        case .task:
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

        case let .recordsLoaded(stored):
            let envelopes = stored.map(\.envelope)
            let keys = learnKeys(envelopes)
            let friendsEffect = run(FriendsFeature(), &state.friends, .recordsStored(envelopes), Action.friends)
            let feedEffect = run(FeedFeature(), &state.feed,
                                 .recordsStored(stored.map { ReceivedRecord($0.envelope, receivedAt: $0.receivedAt) }),
                                 Action.feed)
            // The feed reads my friends' circles from the start, whether or not the fold reports a change.
            let readable = run(FeedFeature(), &state.feed,
                               .readableChanged(State.readableScopes(me: state.me, friends: state.friends.book.friends)),
                               Action.feed)
            let friendsToSync = run(SyncFeature(), &state.sync, .friendsChanged(state.friends.book.friends), Action.sync)
            refreshProfiles(&state)
            return .merge(
                keys, friendsEffect, feedEffect, readable, friendsToSync,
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
            // The book is loaded: catch up on every scope I can read from whoever is reachable.
            return run(SyncFeature(), &state.sync, .catchUp, Action.sync)

        case let .sync(.delegate(.stored(records))):
            let receivedAt = UInt64(max(0, now.timeIntervalSince1970 * 1000))
            let keys = learnKeys(records)
            let friendsEffect = run(FriendsFeature(), &state.friends, .recordsStored(records), Action.friends)
            let feedEffect = run(FeedFeature(), &state.feed,
                                 .recordsStored(records.map { ReceivedRecord($0, receivedAt: receivedAt) }),
                                 Action.feed)
            let name = state.friends.people.profile(of: state.me)?.displayName
            var nameEffect = Effect<Action>.none
            if let name, name != state.displayName {
                state.displayName = name
                nameEffect = announce(name)
            }
            refreshProfiles(&state)
            return .merge(keys, friendsEffect, feedEffect, nameEffect)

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
                let readable = run(FeedFeature(), &state.feed,
                                   .readableChanged(State.readableScopes(me: state.me, friends: friends)),
                                   Action.feed)
                refreshProfiles(&state)
                // A new friend: fetch what they already posted in public.
                let pulls: [Effect<Action>] = added.sorted().map {
                    run(SyncFeature(), &state.sync, .pullScope(.publicLog($0), from: $0), Action.sync)
                }
                return .merge([toSync, readable] + pulls)
            case let .contactLearned(contact):
                return .run { [mesh, peerKeys] _ in
                    peerKeys.learn([contact.identity: contact.publicKey])
                    await mesh.requestPath(contact.identity)
                }
            }

        case let .friends(.openProfile(person)),
             let .friends(.path(.element(id: _, action: .delegate(.openProfile(person))))):
            // FriendsFeature pushed it on its own stack; fill the timeline and fetch.
            refreshProfiles(&state)
            return pullsForProfile(of: person, &state)

        case .friends:
            return .none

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
        }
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
        return .run { [recordStore] send in
            let stored = (try? await recordStore.allReceived(RecordKind.allCases)) ?? []
            await send(.recordsLoaded(stored))
        }
    }

    private func publish(_ envelope: RecordEnvelope, _ state: inout State) -> Effect<Action> {
        run(SyncFeature(), &state.sync, .publish(envelope), Action.sync)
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
            refreshProfiles(&state)
            return .merge(friends, feed, publish(envelope, &state), announce(state.displayName))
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
        }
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
        profile.timeline = timeline(of: person, state)
        if state.profile == nil {
            state.profile = profile
        } else {
            state.profilePath.append(profile)
        }
        return pullsForProfile(of: person, &state)
    }

    /// Opening a profile fetches that person's public log, and their Friends circle if I am in it.
    private func pullsForProfile(of person: IdentityHash, _ state: inout State) -> Effect<Action> {
        guard person != state.me else { return .none }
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
                            status: fresh.status, friends: fresh.friends, people: fresh.people)
            profile.timeline = timeline(of: profile.person, state)
        }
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
            let items = timeline(of: person, state)
            state.friends.path[id: id]?.timeline = items
        }
    }

    /// Hands the mesh the public key of every author not seen before.
    private func learnKeys(_ records: [RecordEnvelope]) -> Effect<Action> {
        var keys: [IdentityHash: Data] = [:]
        let decoder = JSONDecoder()
        for record in records where keys[record.author] == nil {
            if let header = try? decoder.decode(SignedRecord<JSONValue>.self, from: record.bytes) {
                keys[record.author] = header.authorPublicKey
            }
        }
        guard !keys.isEmpty else { return .none }
        return .run { [peerKeys, keys] _ in peerKeys.learn(keys) }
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
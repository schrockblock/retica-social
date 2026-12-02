import Foundation
import ComposableArchitecture
import SocialKernel
import SocialStore

/// The app root: the four tabs, and onboarding until my profile record exists.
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
        @Presents public var onboarding: OnboardingFeature.State?

        public init(me: IdentityHash, displayName: String? = nil, tab: Tab = .feed,
                    onboarding: OnboardingFeature.State? = nil) {
            self.me = me
            self.displayName = displayName
            self.tab = tab
            self.onboarding = onboarding
        }
    }

    public enum Action {
        case task
        case tabSelected(Tab)
        case onboarding(PresentationAction<OnboardingFeature.Action>)
        /// The result of `task`'s profile lookup: my latest profile, or nil when I have none.
        case profileLoaded(ProfileBody?)
    }

    @Dependency(\.recordStore) var recordStore

    public init() {}

    public var body: some ReducerOf<Self> {
        Reduce { state, action in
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
                } else if state.displayName == nil {
                    state.onboarding = OnboardingFeature.State(me: state.me)
                }
                return .none

            case let .tabSelected(tab):
                state.tab = tab
                return .none

            case let .onboarding(.presented(.delegate(.completed(name)))):
                state.displayName = name
                state.onboarding = nil
                return .none

            case .onboarding:
                return .none
            }
        }
        .ifLet(\.$onboarding, action: \.onboarding) {
            OnboardingFeature()
        }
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

import SwiftUI
import ComposableArchitecture
import SocialFeatures
import SocialKernel

public struct AppView: View {
    @Bindable var store: StoreOf<AppFeature>

    public init(store: StoreOf<AppFeature>) {
        self.store = store
    }

    public var body: some View {
        TabView(selection: $store.tab.sending(\.tabSelected)) {
            NavigationStack {
                FeedView(store: store.scope(state: \.feed, action: \.feed))
            }
            .tabItem { Label("Feed", systemImage: "newspaper") }
            .tag(AppFeature.Tab.feed)

            FriendsView(store: store.scope(state: \.friends, action: \.friends))
                .tabItem { Label("Friends", systemImage: "person.2") }
                .badge(store.friends.visibleIncoming.count)
                .tag(AppFeature.Tab.friends)

            placeholder("Groups", message: "Groups you belong to will appear here.")
                .tabItem { Label("Groups", systemImage: "person.3") }
                .tag(AppFeature.Tab.groups)

            MeView(store: store)
                .tabItem { Label("Me", systemImage: "person.crop.circle") }
                .tag(AppFeature.Tab.me)
        }
        .task { await store.send(.task).finish() }
        .sheet(item: $store.scope(state: \.onboarding, action: \.onboarding)) { onboardingStore in
            OnboardingView(store: onboardingStore)
                .interactiveDismissDisabled()
        }
        .sheet(item: $store.scope(state: \.profile, action: \.profile)) { profileStore in
            PresentedProfile(root: profileStore,
                             path: $store.scope(state: \.profilePath, action: \.profilePath))
        }
    }

    private func placeholder(_ title: String, message: String) -> some View {
        NavigationStack {
            ContentUnavailableView(title, systemImage: "tray", description: Text(message))
                .navigationTitle(title)
        }
    }
}

/// A profile opened from the feed, a post or the Me tab, in its own stack so a person tapped in
/// it opens on top.
struct PresentedProfile: View {
    let root: StoreOf<ProfileFeature>
    @Binding var path: Store<StackState<ProfileFeature.State>, StackAction<ProfileFeature.State, ProfileFeature.Action>>
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack(path: $path) {
            ProfileView(store: root)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { dismiss() }
                            .accessibilityIdentifier("profile.done")
                    }
                }
        } destination: { profileStore in
            ProfileView(store: profileStore)
        }
    }
}

/// Shown instead of the app when the identity cannot be used. Plain on purpose.
public struct LaunchProblemView: View {
    let title: String
    let message: String

    public init(title: String, message: String) {
        self.title = title
        self.message = message
    }

    public var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "person.badge.key")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.title2.bold())
                .multilineTextAlignment(.center)
            Text(message)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        .padding(32)
        .frame(maxWidth: 480)
    }
}

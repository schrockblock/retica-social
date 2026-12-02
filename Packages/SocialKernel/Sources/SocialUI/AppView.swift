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
            placeholder("Feed", message: "Posts from your friends and groups will appear here.")
                .tabItem { Label("Feed", systemImage: "newspaper") }
                .tag(AppFeature.Tab.feed)
            placeholder("Friends", message: "Your friends and friend requests will appear here.")
                .tabItem { Label("Friends", systemImage: "person.2") }
                .tag(AppFeature.Tab.friends)
            placeholder("Groups", message: "Groups you belong to will appear here.")
                .tabItem { Label("Groups", systemImage: "person.3") }
                .tag(AppFeature.Tab.groups)
            MeView(displayName: store.displayName, me: store.me)
                .tabItem { Label("Me", systemImage: "person.crop.circle") }
                .tag(AppFeature.Tab.me)
        }
        .task { await store.send(.task).finish() }
        .sheet(item: $store.scope(state: \.onboarding, action: \.onboarding)) { onboardingStore in
            OnboardingView(store: onboardingStore)
                .interactiveDismissDisabled()
        }
    }

    private func placeholder(_ title: String, message: String) -> some View {
        NavigationStack {
            ContentUnavailableView(title, systemImage: "tray", description: Text(message))
                .navigationTitle(title)
        }
    }
}

struct MeView: View {
    let displayName: String?
    let me: IdentityHash

    var body: some View {
        NavigationStack {
            List {
                Section("Name") {
                    Text(displayName ?? "Not set")
                        .font(.title2)
                        .accessibilityIdentifier("me.displayName")
                }
                Section("Identity") {
                    Text(me.hex)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                        .accessibilityIdentifier("me.identityHash")
                }
            }
            .navigationTitle("Me")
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

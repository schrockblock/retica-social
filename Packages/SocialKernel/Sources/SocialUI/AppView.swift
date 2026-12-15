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

            NavigationStack {
                GroupsView(store: store.scope(state: \.groups, action: \.groups))
            }
            .tabItem { Label("Groups", systemImage: "person.3") }
            .badge(store.groups.pending.count)
            .tag(AppFeature.Tab.groups)

            MeView(store: store)
                .tabItem { Label("Me", systemImage: "person.crop.circle") }
                .tag(AppFeature.Tab.me)
        }
        .task { await store.send(.task).finish() }
        // The photo viewer rises from here unless a sheet covers the tabs; then from the sheet.
        .modifier(PhotoViewerPresenter(store: store, isActive: store.profile == nil && store.onboarding == nil))
        .sheet(item: $store.scope(state: \.onboarding, action: \.onboarding)) { onboardingStore in
            OnboardingView(store: onboardingStore)
                .interactiveDismissDisabled()
        }
        .sheet(item: $store.scope(state: \.profile, action: \.profile)) { profileStore in
            PresentedProfile(root: profileStore,
                             path: $store.scope(state: \.profilePath, action: \.profilePath))
                // A sheet is a new presentation: give it the photo state and its own viewer.
                .modifier(PhotoViewerPresenter(store: store, isActive: true))
                .modifier(UnsavedAlert(store: store, isActive: true))
                .modifier(PhotoEnvironment(store: store))
        }
        .modifier(UnsavedAlert(store: store, isActive: store.profile == nil))
        // Every photo tile below reads what is held, and can ask for a retry, through this.
        .modifier(PhotoEnvironment(store: store))
    }

}

/// Says that something I did was not saved, with "Try Again" and a way to let it go. Attached to the
/// tabs and to the profile sheet, as `PhotoViewerPresenter` is and for the same reason.
struct UnsavedAlert: ViewModifier {
    let store: StoreOf<AppFeature>
    let isActive: Bool

    func body(content: Content) -> some View {
        content.alert(
            store.unsavedNotice?.title ?? "",
            // Only the two buttons answer it: closing the alert any other way must not lose a post.
            isPresented: Binding(get: { isActive && store.unsavedNotice != nil }, set: { _ in }),
            presenting: store.unsavedNotice
        ) { notice in
            Button(UnsavedNotice.retry) { store.send(.unsavedRetryTapped) }
                .accessibilityIdentifier("unsaved.retry")
            // Never `.destructive`: iOS then adds a Cancel of its own, which would close the alert and
            // leave the post looking saved.
            Button(notice.letGo, role: notice.letGo == "Discard" ? nil : .cancel) {
                store.send(.unsavedLetGoTapped)
            }
            .accessibilityIdentifier("unsaved.letGo")
        } message: { notice in
            Text(notice.message)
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

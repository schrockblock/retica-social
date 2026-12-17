import SwiftUI
import ComposableArchitecture
import SocialKernel
import SocialFeatures

/// The Feed tab: the composer box, then the cards, newest first. Pull to refresh asks for a
/// catch-up; tapping a card opens the post.
///
/// Push navigation: the parent must put this view inside a `NavigationStack`; the open post is
/// pushed with `navigationDestination(item:)`.
public struct FeedView: View {
    @Bindable var store: StoreOf<FeedFeature>
    /// The photo posts whose cards are on screen; reported once still for a moment.
    @State private var visiblePhotoPosts: Set<RecordID> = []

    public init(store: StoreOf<FeedFeature>) {
        self.store = store
    }

    public static let emptyTitle = "Add a friend to see their posts"

    public var body: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                ComposerView(store: store.scope(state: \.composer, action: \.composer),
                             prompt: store.prompt, myName: store.people.name(of: store.me))
                ComingUpRow(upcoming: { FeedFold.upcoming(in: Array(store.items), now: $0, calendar: .current) }) {
                    store.send(.comingUpTapped)
                }
                if store.items.isEmpty {
                    emptyState
                } else {
                    ForEach(store.items) { item in
                        PostCardView(
                            item: item,
                            authorName: store.people.name(of: item.author),
                            audienceLabel: store.state.audienceLabel(for: item),
                            onAuthorTap: { store.send(.authorTapped(item.author)) },
                            onOpen: { store.send(.postTapped(item.id)) },
                            onPhotoTap: { store.send(.photoTapped(item.id, index: $0)) },
                            onPhotosVisible: { isVisible in
                                if isVisible {
                                    visiblePhotoPosts.insert(item.id)
                                } else {
                                    visiblePhotoPosts.remove(item.id)
                                }
                            },
                            onReact: { store.send(.postTapped(item.id)) },
                            onComment: { store.send(.commentTapped(item.id)) },
                            onAnswer: { store.send(.answerTapped(item.id, $0)) },
                            people: store.people)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
        }
        .background(FeedStyle.page)
        .modifier(PhotoVisibility(visible: visiblePhotoPosts) { store.send(.postsVisible($0)) })
        .refreshable {
            store.send(.refreshPulled)
        }
        .navigationTitle("Feed")
        .navigationDestination(item: $store.scope(state: \.detail, action: \.detail)) { detailStore in
            PostDetailView(store: detailStore)
        }
        .alert($store.scope(state: \.publicAnswerAlert, action: \.publicAnswerAlert))
        .sheet(isPresented: Binding(
            get: { store.showsUpcoming },
            set: { if !$0 { store.send(.comingUpDismissed) } })) {
            NavigationStack {
                UpcomingEventsView(
                    upcoming: { FeedFold.upcoming(in: Array(store.items), now: $0, calendar: .current) },
                    authorName: { store.people.name(of: $0) },
                    onOpen: { id in
                        // Close the list, then open the post on the feed's own stack.
                        store.send(.comingUpDismissed)
                        store.send(.postTapped(id))
                    })
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { store.send(.comingUpDismissed) }
                            .accessibilityIdentifier("comingUp.done")
                    }
                }
            }
        }
        .accessibilityIdentifier("feed")
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "person.2")
                .font(.largeTitle)
                .foregroundStyle(FeedStyle.accent)
            Text(Self.emptyTitle)
                .font(.headline)
            Text("Their posts to friends show up here, newest first.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .padding(.vertical, 40)
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("feed.empty")
    }
}

import SwiftUI
import ComposableArchitecture
import SocialKernel
import SocialFeatures

/// A group's page: a header with the name, member count and a Members button, a composer fixed to
/// the group, then the group's posts newest first as cards.
///
/// Push navigation: shown inside the parent's `NavigationStack`; the open post and the member list
/// are pushed with `navigationDestination(item:)`.
public struct GroupDetailView: View {
    @Bindable var store: StoreOf<GroupDetailFeature>
    @State private var sharing: SharedCode?
    /// The photo posts whose cards are on screen; reported once still for a moment.
    @State private var visiblePhotoPosts: Set<RecordID> = []
    @Environment(\.photoActions) private var photoActions

    /// The code shown by "Share code".
    struct SharedCode: Identifiable {
        let link: GroupLink
        var id: String { link.uri }
    }

    public init(store: StoreOf<GroupDetailFeature>) {
        self.store = store
    }

    public static let emptyTitle = "No posts yet"

    public var body: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                header
                ComposerView(store: store.scope(state: \.composer, action: \.composer),
                             prompt: store.prompt, myName: store.people.name(of: store.me))
                if store.items.isEmpty {
                    VStack(spacing: 6) {
                        Text(Self.emptyTitle).font(.headline)
                        Text("Posts here reach everyone in \(store.circle.name), and nobody else.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .multilineTextAlignment(.center)
                    .padding(.vertical, 32)
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("group.empty")
                } else {
                    ForEach(store.items) { item in
                        PostCardView(
                            item: item,
                            authorName: store.people.name(of: item.author),
                            audienceLabel: store.circle.name,
                            onAuthorTap: { store.send(.authorTapped(item.author)) },
                            onOpen: { store.send(.postTapped(item.id)) },
                            // The group features have no photo actions: these go straight to the app root.
                            onPhotoTap: { photoActions.open(item.id, $0) },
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
            .padding(10)
        }
        .background(FeedStyle.page)
        .modifier(PhotoVisibility(visible: visiblePhotoPosts) { photoActions.groupPostsVisible($0) })
        .navigationTitle(store.circle.name)
        .navigationDestination(item: $store.scope(state: \.post, action: \.post)) { postStore in
            PostDetailView(store: postStore)
        }
        .navigationDestination(item: $store.scope(state: \.members, action: \.members)) { membersStore in
            GroupMembersView(store: membersStore)
        }
        .alert($store.scope(state: \.publicAnswerAlert, action: \.publicAnswerAlert))
        .sheet(item: $sharing) { shared in
            NavigationStack {
                MyCodeView(link: shared.link)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { sharing = nil }
                        }
                    }
            }
        }
        .accessibilityIdentifier("group")
    }

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(store.circle.name)
                    .font(.title2.weight(.bold))
                    .accessibilityIdentifier("group.name")
                if let kind = store.kindLine {
                    Label(kind, systemImage: "globe")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("group.kind")
                }
                Text(store.memberCountText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("group.memberCount")
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 6) {
                Button {
                    store.send(.membersTapped)
                } label: {
                    Label("Members", systemImage: "person.3")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .tint(FeedStyle.accent)
                .accessibilityIdentifier("group.members")
                if let link = store.shareLink {
                    Button {
                        sharing = SharedCode(link: link)
                    } label: {
                        Label(GroupMembersFeature.State.shareCodeTitle, systemImage: "qrcode")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .tint(FeedStyle.accent)
                    .accessibilityIdentifier("group.shareCode")
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: .rect(cornerRadius: FeedStyle.cardCorner))
        .overlay(RoundedRectangle(cornerRadius: FeedStyle.cardCorner).stroke(Color.gray.opacity(0.25)))
    }
}

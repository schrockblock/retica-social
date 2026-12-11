import SwiftUI
import ComposableArchitecture
import SocialFeatures
import SocialKernel

/// One person's profile: avatar, name, ID, bio, the friendship button, their friends list when I
/// can read it, and their posts I may see. Pushed onto (or presented by) the presenter's
/// navigation stack. `extra` goes under the button (the Me tab puts its settings rows there).
public struct ProfileView<Extra: View>: View {
    @Bindable var store: StoreOf<ProfileFeature>
    let extra: Extra
    /// The timeline's photo posts whose cards are on screen; reported once still for a moment.
    @State private var visiblePhotoPosts: Set<RecordID> = []

    public init(store: StoreOf<ProfileFeature>, @ViewBuilder extra: () -> Extra) {
        self.store = store
        self.extra = extra()
    }

    public var body: some View {
        List {
            header
            if store.isBlocked {
                blockedSection
            } else {
                primaryButton
                extra
                if let bio = store.profile?.bio, !bio.isEmpty {
                    Section("About") {
                        Text(bio)
                            .accessibilityIdentifier("profile.bio")
                    }
                }
                friendsSection
                groupsSection
                timeline
            }
        }
        .navigationTitle(store.displayName)
        .modifier(PhotoVisibility(visible: visiblePhotoPosts) { store.send(.postsVisible($0)) })
        .toolbar {
            if store.blockMenu != .none {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        if store.blockMenu == .block {
                            Button("Block", systemImage: "hand.raised", role: .destructive) {
                                store.send(.blockTapped)
                            }
                            .accessibilityIdentifier("profile.menu.block")
                        } else {
                            Button("Unblock", systemImage: "hand.raised.slash") { store.send(.unblockTapped) }
                                .accessibilityIdentifier("profile.menu.unblock")
                        }
                    } label: {
                        Label("More", systemImage: "ellipsis.circle")
                    }
                    .accessibilityIdentifier("profile.menu")
                }
            }
        }
        .confirmationDialog($store.scope(state: \.confirmation, action: \.confirmation))
        .sheet(isPresented: $store.isEditing) {
            NavigationStack {
                editForm
            }
        }
    }

    private var header: some View {
        Section {
            VStack(spacing: 10) {
                PersonAvatar(name: store.displayName, person: store.person, size: 88)
                Text(store.displayName)
                    .font(.title2.weight(.semibold))
                    .accessibilityIdentifier("profile.name")
                if store.profile == nil, !store.isBlocked {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(store.isMe ? "You haven't set a name yet." : "Waiting for their profile…")
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("profile.waiting")
                }
                Text(store.person.hex)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("profile.identity")
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private var primaryButton: some View {
        Section {
            switch store.primaryButton {
            case .editProfile:
                fullWidthButton("Edit profile", systemImage: "pencil") { store.send(.editTapped) }
                    .accessibilityIdentifier("profile.edit")
            case .addFriend:
                fullWidthButton("Add Friend", systemImage: "person.badge.plus") { store.send(.addFriendTapped) }
                    .accessibilityIdentifier("profile.addFriend")
            case .requested:
                Label("Requested", systemImage: "clock")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("profile.requested")
            case .accept:
                fullWidthButton("Accept friend request", systemImage: "person.badge.plus") {
                    store.send(.acceptTapped)
                }
                .accessibilityIdentifier("profile.accept")
            case .friends:
                HStack {
                    Label("Friends", systemImage: "person.2.fill")
                    Spacer()
                    Button("Unfriend", role: .destructive) { store.send(.unfriendTapped) }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("profile.unfriend")
                }
                .accessibilityIdentifier("profile.friends")
            case .unblock:
                fullWidthButton("Unblock", systemImage: "hand.raised.slash") { store.send(.unblockTapped) }
                    .accessibilityIdentifier("profile.unblock")
            }
        }
    }

    /// A blocked person's profile: their name (in the header), this line and Unblock. Nothing else.
    private var blockedSection: some View {
        Section {
            Label(ProfileFeature.blockedLine, systemImage: "hand.raised.fill")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("profile.blocked")
            fullWidthButton("Unblock", systemImage: "hand.raised.slash") { store.send(.unblockTapped) }
                .accessibilityIdentifier("profile.unblock")
        }
    }

    private func fullWidthButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
    }

    @ViewBuilder
    private var friendsSection: some View {
        if let friends = store.friends {
            Section(store.isMe ? "My friends" : "Friends") {
                if friends.isEmpty {
                    Text("No friends yet.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(friends, id: \.self) { person in
                        PersonRow(name: store.people.name(of: person), person: person) {
                            store.send(.friendTapped(person))
                        }
                    }
                }
            }
        } else if !store.isMe {
            Section("Friends") {
                Text("Their friends list is visible once you're friends.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Their public groups (from the cards in their public log), each with Join, "Joined" or
    /// "Joining…". Shown only when there is at least one.
    @ViewBuilder
    private var groupsSection: some View {
        if !store.groupCards.isEmpty {
            Section("Groups") {
                ForEach(store.groupCards, id: \.circle) { pointer in
                    groupCardRow(pointer)
                }
            }
            .accessibilityIdentifier("profile.groups")
        }
    }

    private func groupCardRow(_ pointer: GroupPointer) -> some View {
        let status = store.state.cardStatus(pointer)
        return HStack(spacing: 12) {
            Image(systemName: "person.3.fill")
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(FeedStyle.accent, in: .rect(cornerRadius: 6))
                .accessibilityHidden(true)
            Text(pointer.name)
            Spacer()
            Button(status.title) { store.send(.joinGroupTapped(pointer)) }
                .buttonStyle(.bordered)
                .tint(FeedStyle.accent)
                .disabled(status != .join)
                .accessibilityIdentifier("profile.groups.join")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityIdentifier("profile.groups.row")
    }

    /// Their posts I may see, newest first, as the feed's cards.
    private var timeline: some View {
        Section(store.isMe ? "My posts" : "Posts") {
            if store.timeline.isEmpty {
                Text(store.isMe ? "Your posts will appear here." : "No posts you can see yet.")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("profile.timeline.empty")
            } else {
                ForEach(store.timeline) { item in
                    PostCardView(
                        item: item,
                        authorName: store.people.name(of: item.author),
                        audienceLabel: AudienceBadge.label(for: item.scope, author: item.author, circleNames: [:]),
                        onAuthorTap: {},
                        onPhotoTap: { store.send(.photoTapped(item.id, index: $0)) },
                        onPhotosVisible: { isVisible in
                            if isVisible {
                                visiblePhotoPosts.insert(item.id)
                            } else {
                                visiblePhotoPosts.remove(item.id)
                            }
                        })
                    // The card is its own box: no list cell around it.
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }
        }
        .accessibilityIdentifier("profile.timeline")
    }

    private var editForm: some View {
        Form {
            Section {
                TextField("Name", text: $store.draftName)
                    .accessibilityIdentifier("profile.edit.name")
            } header: {
                Text("Name")
            } footer: {
                if let error = store.editError {
                    Text(error).foregroundStyle(.red)
                }
            }
            Section("Bio") {
                TextField("A few words about you", text: $store.draftBio, axis: .vertical)
                    .lineLimit(3...8)
                    .accessibilityIdentifier("profile.edit.bio")
            }
        }
        .navigationTitle("Edit profile")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { store.send(.editCancelled) }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { store.send(.saveTapped) }
                    .accessibilityIdentifier("profile.edit.save")
            }
        }
    }
}

extension ProfileView where Extra == EmptyView {
    public init(store: StoreOf<ProfileFeature>) {
        self.init(store: store) { EmptyView() }
    }
}

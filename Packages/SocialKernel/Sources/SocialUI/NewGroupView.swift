import SwiftUI
import ComposableArchitecture
import SocialKernel
import SocialFeatures

/// "New group": a name, then friends picked with checkmarks. Create stays disabled until the name
/// is 1 to 60 characters, at least one friend is picked and the group fits 64 members. Adapted from
/// ReTiCAMsgr's `NewGroupView`, with friends in place of announces.
public struct NewGroupView: View {
    @Bindable var store: StoreOf<NewGroupFeature>

    public init(store: StoreOf<NewGroupFeature>) {
        self.store = store
    }

    public static let noFriendsText = "Add a friend first: a group is made from your friends."

    public var body: some View {
        NavigationStack {
            Form {
                Section("Group name") {
                    TextField("Name", text: $store.name)
                        .accessibilityIdentifier("newGroup.name")
                }
                Section {
                    Toggle(NewGroupFeature.State.publicTitle, isOn: $store.isPublic)
                        .accessibilityIdentifier("newGroup.public")
                } footer: {
                    Text(NewGroupFeature.State.publicFootnote)
                }
                if !store.isPublic {
                    friendsSection
                }
                if let error = store.error {
                    Section {
                        Text(error)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("newGroup.error")
                    }
                }
            }
            .navigationTitle("New group")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { store.send(.cancelTapped) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") { store.send(.createTapped) }
                        .disabled(!store.canCreate)
                        .accessibilityIdentifier("newGroup.create")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 460)
        #endif
    }

    private var friendsSection: some View {
        Section {
            if store.friendsByName.isEmpty {
                Text(Self.noFriendsText)
                    .foregroundStyle(.secondary)
            }
            ForEach(store.friendsByName, id: \.self) { person in
                FriendPickRow(name: store.people.name(of: person), person: person,
                              isSelected: store.selected.contains(person)) {
                    store.send(.friendToggled(person))
                }
            }
        } header: {
            Text("Friends")
        } footer: {
            Text(store.countText)
                .foregroundStyle(store.memberCount > CircleBook.maxMembers ? .red : .secondary)
        }
    }
}

/// One friend in a picker: avatar, name, and a checkmark when picked. The whole row is the tap
/// target. Shared by `NewGroupView` and the member list's Add sheet.
struct FriendPickRow: View {
    let name: String
    let person: IdentityHash
    let isSelected: Bool
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 10) {
                InitialsAvatar(name: name, person: person, size: 32)
                Text(name)
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(FeedStyle.accent)
                        .accessibilityLabel("Selected")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("friendPick.row")
    }
}

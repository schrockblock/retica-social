import SwiftUI
import ComposableArchitecture
import SocialKernel
import SocialFeatures

/// A group's member list. Each row opens that person's profile (where Add Friend lives). The owner
/// sees Remove on every other row and Add, Rename and Delete in a menu; everyone else sees Leave.
/// For a group I did not create, a line says who added me. Adapted from ReTiCAMsgr's
/// `GroupInfoView`.
///
/// The rows are a `List`, built lazily, so a full group of 64 scrolls and each row stays tappable.
public struct GroupMembersView: View {
    @Bindable var store: StoreOf<GroupMembersFeature>
    @State private var showingAdd = false
    @State private var renaming = false
    @State private var newName = ""
    @State private var confirmingDelete = false
    @State private var confirmingLeave = false

    public init(store: StoreOf<GroupMembersFeature>) {
        self.store = store
    }

    public var body: some View {
        List {
            if let line = store.addedByLine {
                Section {
                    Text(line)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("members.addedBy")
                }
            }
            if let refusal = store.refusal {
                Section {
                    RefusalLine(message: refusal) { store.send(.refusalDismissed) }
                }
            }
            Section {
                ForEach(store.orderedMembers, id: \.self) { person in
                    row(person)
                }
            } header: {
                Text(store.headerText)
            }
            if !store.isOwner {
                Section {
                    Button("Leave group", role: .destructive) { confirmingLeave = true }
                        .accessibilityIdentifier("members.leave")
                }
            }
        }
        .navigationTitle("Members")
        .toolbar {
            if store.isOwner {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button {
                            showingAdd = true
                        } label: {
                            Label("Add members", systemImage: "person.badge.plus")
                        }
                        .disabled(store.addableFriends.isEmpty || store.circle.members.count >= CircleBook.maxMembers)
                        Button {
                            newName = store.circle.name
                            renaming = true
                        } label: {
                            Label("Rename group", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            confirmingDelete = true
                        } label: {
                            Label("Delete group", systemImage: "trash")
                        }
                    } label: {
                        Label("Manage", systemImage: "ellipsis.circle")
                    }
                    .accessibilityIdentifier("members.manage")
                }
            }
        }
        .sheet(isPresented: $showingAdd) {
            AddGroupMembersSheet(
                candidates: store.addableFriends,
                current: store.circle.members.count,
                name: { store.people.name(of: $0) },
                onAdd: { store.send(.addTapped($0)) })
        }
        .alert("Rename group", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Rename") { store.send(.renameTapped(newName)) }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete this group for everyone?", isPresented: $confirmingDelete,
                            titleVisibility: .visible) {
            Button("Delete group", role: .destructive) { store.send(.deleteTapped) }
        } message: {
            Text("Members keep the posts they already have.")
        }
        .confirmationDialog("Leave this group?", isPresented: $confirmingLeave, titleVisibility: .visible) {
            Button("Leave group", role: .destructive) { store.send(.leaveTapped) }
        }
        .accessibilityIdentifier("members")
    }

    private func row(_ person: IdentityHash) -> some View {
        let name = store.people.name(of: person)
        return HStack(spacing: 8) {
            Button {
                store.send(.memberTapped(person))
            } label: {
                HStack(spacing: 10) {
                    InitialsAvatar(name: name, person: person, size: 36)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(person == store.me ? "\(name) (you)" : name)
                        if person == store.circle.owner {
                            Text("Admin")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("members.row")
            if store.isOwner, person != store.me {
                Button("Remove", role: .destructive) { store.send(.removeTapped(person)) }
                    .buttonStyle(.borderless)
                    .font(.subheadline)
                    .accessibilityIdentifier("members.remove")
            }
        }
    }
}

/// The owner's Add sheet: friends not yet in the group, picked with checkmarks.
struct AddGroupMembersSheet: View {
    let candidates: [IdentityHash]
    let current: Int
    let name: (IdentityHash) -> String
    let onAdd: (Set<IdentityHash>) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<IdentityHash> = []

    private var total: Int { current + selected.count }
    private var canAdd: Bool { !selected.isEmpty && total <= CircleBook.maxMembers }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(candidates, id: \.self) { person in
                        FriendPickRow(name: name(person), person: person, isSelected: selected.contains(person)) {
                            if selected.contains(person) { selected.remove(person) } else { selected.insert(person) }
                        }
                    }
                } footer: {
                    Text("\(total) of \(CircleBook.maxMembers) members")
                        .foregroundStyle(total > CircleBook.maxMembers ? .red : .secondary)
                }
            }
            .navigationTitle("Add members")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        onAdd(selected)
                        dismiss()
                    }
                    .disabled(!canAdd)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 420)
        #endif
    }
}

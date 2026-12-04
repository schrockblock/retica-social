import SwiftUI
import ComposableArchitecture
import SocialKernel
import SocialFeatures

/// The Groups tab: my groups with member counts, "New group", and an empty state. Tapping a group
/// pushes its page.
///
/// Push navigation: the parent must put this view inside a `NavigationStack`.
public struct GroupsView: View {
    @Bindable var store: StoreOf<GroupsFeature>

    public init(store: StoreOf<GroupsFeature>) {
        self.store = store
    }

    public static let emptyTitle = "Create a group from your friends."

    public var body: some View {
        Group {
            if store.groups.isEmpty && store.pending.isEmpty && store.joining.isEmpty && store.invitations.isEmpty {
                emptyState
            } else {
                List {
                    if let refusal = store.refusal {
                        RefusalLine(message: refusal) { store.send(.refusalDismissed) }
                    }
                    if !store.pending.isEmpty {
                        Section {
                            ForEach(store.pending) { group in
                                pendingRow(group)
                            }
                        }
                    }
                    if !store.invitations.isEmpty {
                        Section {
                            ForEach(store.invitations) { invitation in
                                invitationRow(invitation)
                            }
                        }
                    }
                    if !store.joining.isEmpty {
                        Section {
                            ForEach(store.state.joiningList, id: \.pointer.circle) { entry in
                                joiningRow(entry)
                            }
                        }
                    }
                    if !store.groups.isEmpty {
                        Section {
                            ForEach(store.groups) { group in
                                row(group)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Groups")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    store.send(.newGroupTapped)
                } label: {
                    Label("New group", systemImage: "plus")
                }
                .accessibilityIdentifier("groups.new")
            }
        }
        .sheet(item: $store.scope(state: \.newGroup, action: \.newGroup)) { newGroupStore in
            NewGroupView(store: newGroupStore)
        }
        .navigationDestination(item: $store.scope(state: \.detail, action: \.detail)) { detailStore in
            GroupDetailView(store: detailStore)
        }
        .accessibilityIdentifier("groups")
    }

    private func row(_ group: SocialKernel.Circle) -> some View {
        Button {
            store.send(.groupTapped(group.id))
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "person.3.fill")
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(FeedStyle.accent, in: .rect(cornerRadius: 8))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(group.name)
                        .font(.headline)
                    Text(GroupsFeature.memberCountText(store.state.memberCount(of: group)))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if group.kind == .open {
                        Text(GroupDetailFeature.publicGroupText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if let line = store.state.addedByLine(for: group) {
                        Text(line)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("groups.row")
    }

    /// "<Sender> invited you to <Name>" with Join and Decline.
    private func invitationRow(_ invitation: GroupsFeature.Invitation) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: "envelope.fill")
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(FeedStyle.accent.opacity(0.6), in: .rect(cornerRadius: 8))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(store.state.invitationLine(for: invitation))
                        .font(.headline)
                    Text(GroupDetailFeature.publicGroupText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 12) {
                Button("Join") { store.send(.joinTapped(invitation.pointer, via: invitation.from)) }
                    .buttonStyle(.borderedProminent)
                    .tint(FeedStyle.accent)
                    .accessibilityIdentifier("groups.invitation.join")
                Button("Decline") { store.send(.declineInvitationTapped(invitation.id)) }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("groups.invitation.decline")
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("groups.invitation")
    }

    /// A public group I started joining whose charter has not arrived: its name and "Joining…".
    private func joiningRow(_ entry: GroupsFeature.Joining) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "person.3.fill")
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(FeedStyle.accent.opacity(0.4), in: .rect(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.pointer.name)
                    .font(.headline)
                Text(GroupsFeature.joiningText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            ProgressView()
                .controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("groups.joining")
    }

    /// "<Owner> added you to <Group>" with Accept and Decline.
    private func pendingRow(_ group: SocialKernel.Circle) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: "person.3.fill")
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(FeedStyle.accent.opacity(0.6), in: .rect(cornerRadius: 8))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(store.state.pendingLine(for: group))
                        .font(.headline)
                    Text(GroupsFeature.memberCountText(group.members.count))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 12) {
                Button("Accept") { store.send(.acceptTapped(group.id)) }
                    .buttonStyle(.borderedProminent)
                    .tint(FeedStyle.accent)
                    .accessibilityIdentifier("groups.pending.accept")
                Button("Decline") { store.send(.declineTapped(group.id)) }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("groups.pending.decline")
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("groups.pending")
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "person.3")
                .font(.largeTitle)
                .foregroundStyle(FeedStyle.accent)
            Text(Self.emptyTitle)
                .font(.headline)
            Text("Everyone in a group sees its posts, even people who are not friends with each other.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button("New group") { store.send(.newGroupTapped) }
                .buttonStyle(.borderedProminent)
                .tint(FeedStyle.accent)
            if let refusal = store.refusal {
                Text(refusal).font(.caption).foregroundStyle(.red)
            }
        }
        .multilineTextAlignment(.center)
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("groups.empty")
    }
}

/// A refusal shown in place, with a button to dismiss it.
struct RefusalLine: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: "exclamationmark.circle")
            Text(message)
            Spacer()
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Dismiss")
        }
        .font(.subheadline)
        .foregroundStyle(.red)
        .accessibilityIdentifier("refusal")
    }
}

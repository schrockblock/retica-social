import SwiftUI
import ComposableArchitecture
import SocialFeatures
import SocialKernel

/// Me tab > Blocked people: everyone I blocked, newest first, each with Unblock, or an empty state.
/// Adapted from ReTiCAMsgr's `BlockedAddressesView`.
struct BlockedView: View {
    let store: StoreOf<BlockedFeature>

    var body: some View {
        Group {
            if store.isEmpty {
                ContentUnavailableView(
                    BlockedFeature.State.emptyTitle, systemImage: "hand.raised",
                    description: Text(BlockedFeature.State.emptyMessage))
                    .accessibilityIdentifier("blocked.empty")
            } else {
                List(store.rows) { row in
                    HStack(spacing: 12) {
                        PersonAvatar(name: store.state.name(of: row.person), person: row.person, size: 36)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(store.state.name(of: row.person))
                                .font(.headline)
                            if let date = store.state.blockedAt(row.person) {
                                Text("Blocked \(date, style: .date)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button("Unblock") { store.send(.unblockTapped(row.person)) }
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("blocked.unblock")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .accessibilityIdentifier("blocked.row")
                }
            }
        }
        .navigationTitle("Blocked people")
    }
}

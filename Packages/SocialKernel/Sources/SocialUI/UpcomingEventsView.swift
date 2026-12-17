import SwiftUI
import SocialKernel
import SocialFeatures

/// The row at the top of the feed, "Coming up: Potluck, Saturday 5 PM", when at least one event
/// I can see is neither cancelled nor over. It re-checks every minute, so an event that ends while
/// the feed is open leaves the row (and the row leaves when none are left) without a relaunch.
struct ComingUpRow: View {
    /// The events still ahead at `now`, soonest first (`FeedFeature.State.upcoming`).
    let upcoming: (Date) -> [FeedItem]
    let onTap: () -> Void

    var body: some View {
        TimelineView(.everyMinute) { _ in
            let now = Date.now
            let events = upcoming(now)
            if let first = events.first, let event = first.event {
                Button(action: onTap) {
                    HStack(spacing: 8) {
                        Image(systemName: "calendar")
                            .foregroundStyle(FeedStyle.accent)
                        Text(EventText.comingUpLine(event.details, now: now))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if events.count > 1 {
                            Text("+\(events.count - 1)")
                                .foregroundStyle(.secondary)
                        }
                        Image(systemName: "chevron.right")
                            .foregroundStyle(.secondary)
                    }
                    .font(.subheadline.weight(.semibold))
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.background, in: .rect(cornerRadius: FeedStyle.cardCorner))
                    .overlay(RoundedRectangle(cornerRadius: FeedStyle.cardCorner).stroke(Color.gray.opacity(0.25)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("feed.comingUp")
            }
        }
    }
}

/// "Coming up": every event I can see that is neither cancelled nor over, soonest first. A row
/// opens the post. Re-checked every minute, as the row is.
struct UpcomingEventsView: View {
    let upcoming: (Date) -> [FeedItem]
    let authorName: (IdentityHash) -> String
    let onOpen: (RecordID) -> Void

    var body: some View {
        TimelineView(.everyMinute) { _ in
            let events = upcoming(.now)
            List {
                if events.isEmpty {
                    Text("Nothing coming up")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("comingUp.empty")
                }
                ForEach(events) { item in
                    if let event = item.event {
                        Button {
                            onOpen(item.id)
                        } label: {
                            row(item, event: event)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("comingUp.row")
                    }
                }
            }
        }
        .navigationTitle("Coming Up")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .accessibilityIdentifier("comingUp")
    }

    private func row(_ item: FeedItem, event: FeedEvent) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(EventText.dateRange(event.details))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(FeedStyle.accent)
            Text(event.details.title)
                .font(.headline)
            if let place = event.details.place {
                Text(place)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                Text(authorName(item.author))
                if let count = EventText.countLine(event) {
                    Text("·")
                    Text(count)
                }
                if event.myAnswer == .going {
                    Text("·")
                    Text("You're going").foregroundStyle(FeedStyle.accent)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

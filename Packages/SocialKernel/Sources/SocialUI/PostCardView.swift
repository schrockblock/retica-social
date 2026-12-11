import SwiftUI
import SocialKernel
import SocialFeatures

/// The house look: early Facebook. Plain white cards on a light grey page, one blue accent.
enum FeedStyle {
    static let accent = Color(red: 0.231, green: 0.349, blue: 0.596)   // #3b5998
    static let page = Color.gray.opacity(0.12)
    static let cardCorner: CGFloat = 4
}

/// One post as a card: avatar, author (tappable), audience badge and time, text, photos, then a
/// line with the reaction summary and comment count. Plain values in, callbacks out, so the feed,
/// a profile timeline and a group page can all show it.
///
/// Photos: a grid under the text (`PhotoGridView`); the text line is left out of a post that is
/// photos alone. Which tiers are held comes from the environment (`PhotoEnvironment`).
public struct PostCardView: View {
    let item: FeedItem
    let authorName: String
    let audienceLabel: String
    let onAuthorTap: () -> Void
    /// nil when the card is already the open post.
    let onOpen: (() -> Void)?
    /// A photo was tapped: its index among the post's photos. nil leaves the photos untappable.
    let onPhotoTap: ((Int) -> Void)?
    /// A card with photos came on screen (true) or left it (false). Never called for a text post.
    let onPhotosVisible: ((Bool) -> Void)?

    public init(item: FeedItem, authorName: String, audienceLabel: String,
                onAuthorTap: @escaping () -> Void, onOpen: (() -> Void)? = nil,
                onPhotoTap: ((Int) -> Void)? = nil, onPhotosVisible: ((Bool) -> Void)? = nil) {
        self.item = item
        self.authorName = authorName
        self.audienceLabel = audienceLabel
        self.onAuthorTap = onAuthorTap
        self.onOpen = onOpen
        self.onPhotoTap = onPhotoTap
        self.onPhotosVisible = onPhotosVisible
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if !item.text.isEmpty {
                Text(item.text)
                    .font(.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !item.media.isEmpty {
                PhotoGridView(items: item.media, onTap: onPhotoTap)
                    .onAppear { onPhotosVisible?(true) }
                    .onDisappear { onPhotosVisible?(false) }
            }
            if !item.reactions.isEmpty || !item.comments.isEmpty {
                Divider()
                footer
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: .rect(cornerRadius: FeedStyle.cardCorner))
        .overlay(RoundedRectangle(cornerRadius: FeedStyle.cardCorner).stroke(Color.gray.opacity(0.25)))
        .contentShape(Rectangle())
        .onTapGesture { onOpen?() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("post.card")
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            Button(action: onAuthorTap) {
                PersonAvatar(name: authorName, person: item.author)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(authorName)
            VStack(alignment: .leading, spacing: 2) {
                Button(action: onAuthorTap) {
                    Text(authorName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(FeedStyle.accent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("post.author")
                HStack(spacing: 4) {
                    // Re-rendered every 30 s so "now" becomes "1 min. ago" without a new post.
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        Text(Self.relativeTime(Self.date(item.sortTime), now: context.date))
                    }
                    Text("·")
                    AudienceBadgeView(label: audienceLabel)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    private var footer: some View {
        HStack {
            if !item.reactions.isEmpty {
                Text(Self.reactionSummary(item.reactions))
                    .accessibilityIdentifier("post.reactions")
            }
            Spacer()
            if !item.comments.isEmpty {
                Text(item.comments.count == 1 ? "1 comment" : "\(item.comments.count) comments")
                    .accessibilityIdentifier("post.comments")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func date(_ millis: UInt64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(millis) / 1000)
    }

    /// "now", "2 min. ago", "yesterday": `date` relative to `now`.
    static func relativeTime(_ date: Date, now: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.dateTimeStyle = .named
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: min(date, now), relativeTo: now)
    }

    /// "👍 2  ❤️ 1", in the order the app offers them.
    static func reactionSummary(_ reactions: [String: Int]) -> String {
        let known = ReactionBody.choices.filter { reactions[$0, default: 0] > 0 }
        let others = reactions.keys.filter { !ReactionBody.choices.contains($0) }.sorted()
        return (known + others).map { "\($0) \(reactions[$0] ?? 0)" }.joined(separator: "  ")
    }
}

/// "Public", "Friends" or a circle's name, with a matching glyph.
struct AudienceBadgeView: View {
    let label: String

    var body: some View {
        Label {
            Text(label)
        } icon: {
            Image(systemName: label == "Public" ? "globe" : label == "Friends" ? "person.2.fill" : "person.3.fill")
        }
        .labelStyle(.titleAndIcon)
        .accessibilityLabel("Audience: \(label)")
        .accessibilityIdentifier("post.audience")
    }
}

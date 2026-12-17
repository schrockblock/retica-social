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
/// line with the reaction summary (three emoji and the total) and comment count, then "React" and
/// "Comment" buttons when the caller wants them. Plain values in, callbacks out, so the feed,
/// a profile timeline and a group page can all show it.
///
/// Event: a block above the text (`EventBlockView`): when, title, place, the count, and "I'm going" /
/// "Can't go" when `onAnswer` is set. Its count line opens the names when `people` is given.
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
    /// The card's "React" button. The button row shows when this or `onComment` is set.
    let onReact: (() -> Void)?
    /// The card's "Comment" button.
    let onComment: (() -> Void)?
    /// An event's "I'm going" / "Can't go". nil: the event shows no buttons.
    let onAnswer: ((RSVPBody.Answer) -> Void)?
    /// Names for the event's "who is going" list. nil: the count line opens nothing.
    let people: People?

    public init(item: FeedItem, authorName: String, audienceLabel: String,
                onAuthorTap: @escaping () -> Void, onOpen: (() -> Void)? = nil,
                onPhotoTap: ((Int) -> Void)? = nil, onPhotosVisible: ((Bool) -> Void)? = nil,
                onReact: (() -> Void)? = nil, onComment: (() -> Void)? = nil,
                onAnswer: ((RSVPBody.Answer) -> Void)? = nil, people: People? = nil) {
        self.item = item
        self.authorName = authorName
        self.audienceLabel = audienceLabel
        self.onAuthorTap = onAuthorTap
        self.onOpen = onOpen
        self.onPhotoTap = onPhotoTap
        self.onPhotosVisible = onPhotosVisible
        self.onReact = onReact
        self.onComment = onComment
        self.onAnswer = onAnswer
        self.people = people
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let event = item.event {
                EventBlockView(event: event, people: people, onAnswer: onAnswer)
            }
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
            if onReact != nil || onComment != nil {
                Divider()
                actions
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
                let summary = ReactionBody.summary(item.reactions)
                Text(summary.emoji.joined() + " \(summary.total)")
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

    /// "React" and "Comment", each half the card's width. Buttons take their own taps ahead of the
    /// card's tap-to-open gesture.
    private var actions: some View {
        HStack(spacing: 0) {
            if let onReact {
                actionButton("React", systemImage: "hand.thumbsup", id: "post.react", action: onReact)
            }
            if let onComment {
                actionButton("Comment", systemImage: "bubble.left", id: "post.comment", action: onComment)
            }
        }
    }

    private func actionButton(_ title: String, systemImage: String, id: String,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(FeedStyle.accent)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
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

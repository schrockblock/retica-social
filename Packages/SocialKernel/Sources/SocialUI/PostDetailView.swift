import SwiftUI
import ComposableArchitecture
import SocialKernel
import SocialFeatures

/// One post: the card, a reaction bar, the comments (each author tappable, the comment-thread
/// route to a friend request) and a comment field pinned to the bottom.
public struct PostDetailView: View {
    @Bindable var store: StoreOf<PostDetailFeature>
    /// "+" was tapped: the system emoji chooser is up.
    @State private var isPickingEmoji = false

    public init(store: StoreOf<PostDetailFeature>) {
        self.store = store
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                PostCardView(
                    item: store.item,
                    authorName: store.people.name(of: store.item.author),
                    audienceLabel: store.audienceLabel,
                    onAuthorTap: { store.send(.authorTapped(store.item.author)) },
                    onPhotoTap: { store.send(.photoTapped(store.item.id, index: $0)) },
                    // The open post is on screen: its screen-size photos are wanted.
                    onPhotosVisible: { isVisible in
                        if isVisible { store.send(.postsVisible([store.item.id])) }
                    },
                    onAnswer: { store.send(.answerTapped(store.item.id, $0)) },
                    people: store.people)
                if let event = store.item.event {
                    eventActions(event)
                }
                reactionBar
                if store.item.author == store.me {
                    Button(role: .destructive) {
                        store.send(.deleteTapped(store.item.id))
                    } label: {
                        Label("Delete post", systemImage: "trash")
                            .font(.subheadline)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 4)
                    .accessibilityIdentifier("post.delete")
                }
                comments
            }
            .padding(10)
        }
        .background(FeedStyle.page)
        .safeAreaInset(edge: .bottom) { commentField }
        .navigationTitle("Post")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .confirmationDialog($store.scope(state: \.confirmDelete, action: \.confirmDelete))
        .alert($store.scope(state: \.publicAnswerAlert, action: \.publicAnswerAlert))
        .modifier(EventAlertAfterDialog(store: store, inEditSheet: false))
        .sheet(isPresented: Binding(
            get: { store.eventEdit != nil },
            set: { if !$0, store.eventEdit != nil { store.send(.eventEditDismissed) } })) {
            if let editing = store.eventEdit {
                // Not `Binding($store.eventEdit)`: that force-unwraps while the sheet is closing.
                EventEditSheet(draft: Binding(
                    get: { store.eventEdit ?? editing },
                    set: { draft in if store.eventEdit != nil { $store.eventEdit.wrappedValue = draft } }),
                               canSave: store.canSaveEventEdit, error: store.error,
                               onSave: { store.send(.eventEditSaveTapped) },
                               onCancel: { store.send(.eventEditDismissed) })
                    // "Change this event?" comes up over the sheet.
                    .modifier(EventAlertAfterDialog(store: store, inEditSheet: true))
            }
        }
    }

    /// Under an event's card: the "changed since you said you were going" note, "Add to Calendar",
    /// and for the host "Edit event" and "Cancel event". Re-checked every minute, so the calendar
    /// button goes when the event is over.
    private func eventActions(_ event: FeedEvent) -> some View {
        TimelineView(.everyMinute) { _ in
            let open = !event.cancelled && !EventText.isOver(event.details, now: .now)
            VStack(alignment: .leading, spacing: 10) {
                if event.changedSinceMyAnswer, !event.cancelled {
                    Label(Self.changedNote, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("event.changedNote")
                }
                if open {
                    AddToCalendarButton(details: event.details, notes: store.item.text)
                }
                if store.canChangeEvent {
                    eventRowButton("Edit event", systemImage: "pencil", id: "event.edit.open") {
                        store.send(.editEventTapped)
                    }
                    eventRowButton("Cancel event", systemImage: "calendar.badge.minus", id: "event.cancel",
                                   role: .destructive) {
                        store.send(.cancelEventTapped)
                    }
                }
            }
        }
    }

    static let changedNote =
        "The time or place changed after you said you were going. A copy in your calendar won't update."

    private func eventRowButton(_ title: String, systemImage: String, id: String, role: ButtonRole? = nil,
                                action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            Label(title, systemImage: systemImage)
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(role == .destructive ? Color.red : FeedStyle.accent)
        .padding(.horizontal, 4)
        .accessibilityIdentifier(id)
    }

    /// The five offered emoji, then any other emoji the post has, sideways-scrolling; then "+",
    /// which opens the system emoji chooser for any other emoji.
    private var reactionBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(ReactionBody.bar(store.item.reactions), id: \.self) { emoji in
                    reactionChip(emoji)
                }
                Button {
                    isPickingEmoji = true
                } label: {
                    Image(systemName: "plus")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(FeedStyle.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(minWidth: 44, minHeight: 32)
                        .background(Color.gray.opacity(0.1), in: .rect(cornerRadius: 4))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("More reactions")
                .accessibilityIdentifier("post.react.more")
            }
        }
        .background {
            EmojiPicker(isActive: $isPickingEmoji) { store.send(.reactionTapped($0)) }
        }
    }

    private func reactionChip(_ emoji: String) -> some View {
        let chosen = store.item.myReaction == emoji
        let count = store.item.reactions[emoji, default: 0]
        return Button {
            store.send(.reactionTapped(emoji))
        } label: {
            HStack(spacing: 3) {
                Text(emoji)
                if count > 0 {
                    Text("\(count)").font(.caption)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(minWidth: 52, minHeight: 32)
            .background(chosen ? FeedStyle.accent.opacity(0.18) : Color.gray.opacity(0.1),
                        in: .rect(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4)
                .stroke(chosen ? FeedStyle.accent : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(chosen ? "\(emoji), your reaction" : emoji)
        .accessibilityIdentifier("post.react.\(emoji)")
    }

    @ViewBuilder
    private var comments: some View {
        if store.item.comments.isEmpty {
            Text("No comments yet")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(store.item.comments) { comment in
                    commentRow(comment)
                    if comment.id != store.item.comments.last?.id {
                        Divider()
                    }
                }
            }
            .background(.background, in: .rect(cornerRadius: FeedStyle.cardCorner))
            .overlay(RoundedRectangle(cornerRadius: FeedStyle.cardCorner).stroke(Color.gray.opacity(0.25)))
        }
    }

    private func commentRow(_ comment: FeedComment) -> some View {
        let name = store.people.name(of: comment.author)
        return HStack(alignment: .top, spacing: 8) {
            Button {
                store.send(.authorTapped(comment.author))
            } label: {
                InitialsAvatar(name: name, person: comment.author, size: 32)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(name)
            VStack(alignment: .leading, spacing: 2) {
                Button {
                    store.send(.authorTapped(comment.author))
                } label: {
                    Text(name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(FeedStyle.accent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("comment.author")
                Text(comment.text)
                    .font(.subheadline)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 8) {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        Text(PostCardView.relativeTime(PostCardView.date(comment.time), now: context.date))
                    }
                    if comment.author == store.me {
                        Button("Delete") {
                            store.send(.deleteTapped(comment.id))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("comment.delete")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var commentField: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let error = store.error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            HStack(alignment: .bottom, spacing: 8) {
                GrowingTextField(placeholder: "Write a comment…", text: $store.commentDraft,
                                 isFocused: $store.focusComment, maxLines: 5)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.gray.opacity(0.12), in: .rect(cornerRadius: 16))
                    .accessibilityIdentifier("comment.text")
                Button {
                    store.send(.commentSubmitted)
                } label: {
                    Text("Send")
                        .font(.subheadline.weight(.semibold))
                        .padding(.vertical, 8)
                }
                .buttonStyle(.plain)
                .foregroundStyle(store.canComment ? FeedStyle.accent : Color.secondary)
                .disabled(!store.canComment)
                .accessibilityIdentifier("comment.send")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

/// The event's confirmations ("Change this event?", "Cancel this event?"), shown from the page, or
/// from the "Edit event" sheet while it is open, never both.
///
/// "Cancel Event" in the delete dialog closes the dialog and asks "Cancel this event?" in the same
/// step. iOS cannot present an alert while the dialog is still going away, so the alert is held
/// back until the dialog has had time to leave.
private struct EventAlertAfterDialog: ViewModifier {
    @Bindable var store: StoreOf<PostDetailFeature>
    let inEditSheet: Bool
    @State private var holding = false

    func body(content: Content) -> some View {
        let scoped = $store.scope(state: \.confirmEvent, action: \.confirmEvent)
        let here = inEditSheet == (store.eventEdit != nil)
        content
            .alert(Binding(
                get: { here && !holding ? scoped.wrappedValue : nil },
                set: { scoped.wrappedValue = $0 }))
            .onChange(of: store.confirmDelete == nil) { _, closed in
                guard closed, !inEditSheet else { return }
                holding = true
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(450))
                    holding = false
                }
            }
    }
}

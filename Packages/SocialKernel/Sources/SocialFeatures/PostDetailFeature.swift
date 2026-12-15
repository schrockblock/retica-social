import Foundation
import ComposableArchitecture
import SocialKernel

/// One post with its comments: comment, react, delete my own post or comment, open an author.
///
/// Every record it makes goes in the post's own scope, so it reaches exactly the post's audience,
/// and is handed up as `delegate(.publish)`. The parent refolds and writes the new `item` back.
@Reducer
public struct PostDetailFeature {
    @ObservableState
    public struct State: Equatable {
        public var me: IdentityHash
        public var item: FeedItem
        public var people: People
        /// The names of group circles, for the audience badge.
        public var circleNames: [CircleID: String]
        public var commentDraft: String
        /// The comment field has focus (true when the page was opened by a card's Comment button).
        public var focusComment: Bool
        public var error: String?
        @Presents public var confirmDelete: ConfirmationDialogState<Action.ConfirmDelete>?

        public init(me: IdentityHash, item: FeedItem, people: People = People(),
                    circleNames: [CircleID: String] = [:], commentDraft: String = "",
                    focusComment: Bool = false) {
            self.me = me
            self.item = item
            self.people = people
            self.circleNames = circleNames
            self.commentDraft = commentDraft
            self.focusComment = focusComment
            error = nil
            confirmDelete = nil
        }

        public var audienceLabel: String {
            AudienceBadge.label(for: item.scope, author: item.author, circleNames: circleNames)
        }

        public var canComment: Bool { CommentBody.validText(commentDraft) != nil }
    }

    public enum Action: BindableAction {
        case binding(BindingAction<State>)
        case commentSubmitted
        case reactionTapped(String)
        /// The post's id or one of its comments' ids. Ignored unless it is mine.
        case deleteTapped(RecordID)
        case confirmDelete(PresentationAction<ConfirmDelete>)
        case authorTapped(IdentityHash)
        /// The posts on screen now: this post, while its page is showing.
        case postsVisible([RecordID])
        /// One of this post's photos was tapped.
        case photoTapped(RecordID, index: Int)
        case delegate(Delegate)

        public enum ConfirmDelete: Equatable, Sendable {
            case delete(RecordID)
        }

        @CasePathable
        public enum Delegate: Equatable {
            /// A signed `comment`, `reaction` or `retract` record in the post's scope.
            case publish(RecordEnvelope)
            case openProfile(IdentityHash)
            /// This post has photos and is on screen: their screen-size versions are wanted.
            case postsVisible([RecordID])
            /// Open the photo viewer on this post at this photo.
            case openPhoto(RecordID, index: Int)
        }
    }

    public static let invalidCommentMessage = "Write 1 to 1,000 characters."
    public static let signingFailedMessage = "That could not be signed."

    @Dependency(\.signer) var signer
    @Dependency(\.date.now) var now

    public init() {}

    public var body: some ReducerOf<Self> {
        BindingReducer()
        Reduce { state, action in
            switch action {
            case .binding:
                state.error = nil
                return .none

            case .commentSubmitted:
                guard let text = CommentBody.validText(state.commentDraft) else {
                    state.error = Self.invalidCommentMessage
                    return .none
                }
                guard let envelope = sign(CommentBody(post: state.item.id, text: text), kind: .comment,
                                          in: state.item.scope)
                else {
                    state.error = Self.signingFailedMessage
                    return .none
                }
                state.commentDraft = ""
                state.error = nil
                return .send(.delegate(.publish(envelope)))

            case let .reactionTapped(emoji):
                guard ReactionBody.isValidEmoji(emoji) else { return .none }
                // Choosing my current reaction again takes it away (an empty emoji, not a retract).
                let chosen = state.item.myReaction == emoji ? "" : emoji
                guard let envelope = sign(ReactionBody(target: state.item.id, emoji: chosen), kind: .reaction,
                                          in: state.item.scope)
                else {
                    state.error = Self.signingFailedMessage
                    return .none
                }
                return .send(.delegate(.publish(envelope)))

            case let .deleteTapped(target):
                guard isMine(target, in: state) else { return .none }
                let isPost = target == state.item.id
                state.confirmDelete = ConfirmationDialogState {
                    TextState(isPost ? "Delete this post?" : "Delete this comment?")
                } actions: {
                    ButtonState(role: .destructive, action: .delete(target)) {
                        TextState("Delete")
                    }
                    ButtonState(role: .cancel) {
                        TextState("Cancel")
                    }
                } message: {
                    TextState(isPost
                              ? "It will be removed for everyone who can see it."
                              : "It will be removed for everyone who can see this post.")
                }
                return .none

            case let .confirmDelete(.presented(.delete(target))):
                guard isMine(target, in: state),
                      let envelope = sign(RetractBody(target: target), kind: .retract, in: state.item.scope)
                else { return .none }
                return .send(.delegate(.publish(envelope)))

            case .confirmDelete:
                return .none

            case let .authorTapped(person):
                return .send(.delegate(.openProfile(person)))

            case let .postsVisible(visible):
                guard visible.contains(state.item.id), !state.item.media.isEmpty else { return .none }
                return .send(.delegate(.postsVisible([state.item.id])))

            case let .photoTapped(post, index):
                guard post == state.item.id, state.item.media.indices.contains(index) else { return .none }
                return .send(.delegate(.openPhoto(post, index: index)))

            case .delegate:
                return .none
            }
        }
        .ifLet(\.$confirmDelete, action: \.confirmDelete)
    }

    private func isMine(_ target: RecordID, in state: State) -> Bool {
        if target == state.item.id { return state.item.author == state.me }
        return state.item.comments.contains { $0.id == target && $0.author == state.me }
    }

    private func sign<Body: Codable & Equatable & Sendable>(_ body: Body, kind: RecordKind, in scope: SocialKernel.Scope) -> RecordEnvelope? {
        let issuedAt = UInt64(max(0, now.timeIntervalSince1970 * 1000))
        guard let record = try? signer.sign(body, kind: kind, scope: scope, issuedAt: issuedAt) else { return nil }
        return RecordEnvelope(record)
    }
}

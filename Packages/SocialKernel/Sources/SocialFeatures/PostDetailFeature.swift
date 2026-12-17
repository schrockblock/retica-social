import Foundation
import ComposableArchitecture
import SocialKernel

extension SharedKey where Self == AppStorageKey<Bool>.Default {
    /// Whether I said yes, on this device, to answering a Public event where anyone with the host's
    /// ID can see my answer. Asked once, before the first such answer ever; shared by the feed, the
    /// group pages and the post page.
    public static var publicEventAnswersAgreed: Self {
        Self[.appStorage("reticasocialPublicEventAnswersAgreed"), default: false]
    }
}

/// The question asked before my first answer ever on a Public event.
public enum PublicAnswerAlert: Equatable, Sendable {
    /// Yes: remember it, and send this answer to this post.
    case answer(RecordID, RSVPBody.Answer)
}

/// Answering an event ("I'm going", "Can't go"), the same on the feed, a group page and a post's
/// page. Pure: the reducers sign and publish what it decides.
public enum EventAnswering {
    public static let goingLabel = "I'm going"
    public static let cantGoLabel = "Can't go"

    public enum Outcome: Equatable {
        /// Not an event, cancelled, over, or nothing to change: nothing is sent.
        case refused
        /// A Public event and the first answer ever on this device: ask first.
        case ask(AlertState<PublicAnswerAlert>)
        /// Send this answer.
        case send(RSVPBody)
    }

    /// Whether `event` still takes answers at `now`: not cancelled and not over
    /// (`EventDetails.over(in:)` in `calendar`).
    public static func isOpen(_ event: FeedEvent, now: Date, calendar: Calendar) -> Bool {
        !event.cancelled && now < event.details.over(in: calendar)
    }

    /// What tapping `tapped` on `item` does. Tapping my current answer takes it back (`none`);
    /// tapping the other changes it. The question is asked only for a `going` or `cantGo` on
    /// someone else's event where anyone may see my answer, until I say yes once (`agreed`): a
    /// Public event, or one in a public group (`openGroups`, the public groups' names by id).
    public static func answer(
        _ tapped: RSVPBody.Answer, to item: FeedItem, me: IdentityHash, people: People,
        openGroups: [CircleID: String], agreed: Bool, now: Date, calendar: Calendar
    ) -> Outcome {
        guard let event = item.event, isOpen(event, now: now, calendar: calendar) else { return .refused }
        let chosen: RSVPBody.Answer = tapped == event.myAnswer ? .none : tapped
        guard chosen != event.myAnswer else { return .refused }
        if chosen != .none, !agreed, item.author != me {
            switch item.scope {
            case .publicLog:
                return .ask(alert(chosen, to: item, hostName: people.name(of: item.author)))
            case let .circle(id):
                if let group = openGroups[id] {
                    return .ask(alert(chosen, to: item, message: publicGroupAnswerMessage(groupName: group)))
                }
            case .direct:
                break
            }
        }
        return .send(RSVPBody(post: item.id, answer: chosen))
    }

    /// After yes to the question: `answer` (what was asked about) if the event still takes answers
    /// and it is not already my answer; else nothing.
    public static func confirmed(_ answer: RSVPBody.Answer, to item: FeedItem, now: Date,
                                 calendar: Calendar) -> RSVPBody? {
        guard let event = item.event, isOpen(event, now: now, calendar: calendar),
              answer != event.myAnswer else { return nil }
        return RSVPBody(post: item.id, answer: answer)
    }

    /// My `rsvp` record for `body`, in the post's scope; nil if it cannot be signed.
    static func sign(_ body: RSVPBody, in scope: SocialKernel.Scope, signer: Signer, at issuedAt: UInt64) -> RecordEnvelope? {
        guard let record = try? signer.sign(body, kind: .rsvp, scope: scope, issuedAt: issuedAt) else { return nil }
        return RecordEnvelope(record)
    }

    /// "Anyone with <host>'s ID can see your answer."
    public static func publicAnswerMessage(hostName: String) -> String {
        "Anyone with \(hostName)'s ID can see your answer."
    }

    /// "Anyone can see your answer in <group name>." (an event in a public group).
    public static func publicGroupAnswerMessage(groupName: String) -> String {
        "Anyone can see your answer in \(groupName)."
    }

    static func alert(_ answer: RSVPBody.Answer, to item: FeedItem, hostName: String) -> AlertState<PublicAnswerAlert> {
        alert(answer, to: item, message: publicAnswerMessage(hostName: hostName))
    }

    static func alert(_ answer: RSVPBody.Answer, to item: FeedItem, message: String) -> AlertState<PublicAnswerAlert> {
        AlertState {
            TextState("Answer in public?")
        } actions: {
            ButtonState(action: .answer(item.id, answer)) {
                TextState(answer == .cantGo ? cantGoLabel : goingLabel)
            }
            ButtonState(role: .cancel) {
                TextState("Cancel")
            }
        } message: {
            TextState(message)
        }
    }
}

/// One post with its comments: comment, react, delete my own post or comment, open an author.
///
/// Every record it makes goes in the post's own scope, so it reaches exactly the post's audience,
/// and is handed up as `delegate(.publish)`. The parent refolds and writes the new `item` back.
///
/// An event's page also answers it (`EventAnswering`), and its host edits it (`editEventTapped`,
/// then `eventEditSaveTapped`) or cancels it (`cancelEventTapped`), each confirmed. A cancelled
/// event cannot be edited. Deleting an event someone else is going to suggests cancelling it.
@Reducer
public struct PostDetailFeature {
    @ObservableState
    public struct State: Equatable {
        public var me: IdentityHash
        public var item: FeedItem
        public var people: People
        /// The names of group circles, for the audience badge.
        public var circleNames: [CircleID: String]
        /// The public groups' names by id: an event in one asks before my first answer, as a
        /// Public event does.
        public var openGroups: [CircleID: String]
        public var commentDraft: String
        /// The comment field has focus (true when the page was opened by a card's Comment button).
        public var focusComment: Bool
        public var error: String?
        @Presents public var confirmDelete: ConfirmationDialogState<Action.ConfirmDelete>?
        /// The question before my first answer ever on a Public event or one in a public group.
        @Presents public var publicAnswerAlert: AlertState<PublicAnswerAlert>?
        /// I said yes to that question on this device.
        @Shared(.publicEventAnswersAgreed) public var publicAnswersAgreed: Bool
        /// The host's "Edit event" form, while it is open: the details being changed.
        public var eventEdit: EventDraft?
        /// "Save" on the edit form, or "Cancel event": asked before anything is sent.
        @Presents public var confirmEvent: AlertState<Action.ConfirmEvent>?

        public init(me: IdentityHash, item: FeedItem, people: People = People(),
                    circleNames: [CircleID: String] = [:], openGroups: [CircleID: String] = [:],
                    commentDraft: String = "", focusComment: Bool = false) {
            self.me = me
            self.item = item
            self.people = people
            self.circleNames = circleNames
            self.openGroups = openGroups
            self.commentDraft = commentDraft
            self.focusComment = focusComment
            error = nil
            confirmDelete = nil
        }

        public var audienceLabel: String {
            AudienceBadge.label(for: item.scope, author: item.author, circleNames: circleNames)
        }

        public var canComment: Bool { CommentBody.validText(commentDraft) != nil }

        /// I posted this event: "Edit event" and "Cancel event" are mine to use.
        public var isHost: Bool { item.event != nil && item.author == me }

        /// "Edit event" and "Cancel event" show: my event, not cancelled.
        public var canChangeEvent: Bool { isHost && item.event?.cancelled == false }

        /// "Save" on the edit form is enabled: the draft is within the limits.
        public var canSaveEventEdit: Bool { eventEdit?.isValid ?? false }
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
        /// "I'm going" (`going`) or "Can't go" (`cantGo`) on this post's event. Tapping my current
        /// answer takes it back. Ignored for another post, or a cancelled or ended event.
        case answerTapped(RecordID, RSVPBody.Answer)
        case publicAnswerAlert(PresentationAction<PublicAnswerAlert>)
        /// The host's "Edit event": opens the form with the current details.
        case editEventTapped
        /// "Save" on the edit form: asks before sending.
        case eventEditSaveTapped
        /// The edit form was closed without saving.
        case eventEditDismissed
        /// The host's "Cancel event": asks before sending.
        case cancelEventTapped
        case confirmEvent(PresentationAction<ConfirmEvent>)
        /// "Cancel Event" in the delete dialog, once the dialog has had time to close: now ask
        /// "Cancel this event?" (iOS cannot present an alert while a dialog is still closing).
        case cancelEventAlertDue
        case delegate(Delegate)

        public enum ConfirmDelete: Equatable, Sendable {
            case delete(RecordID)
            /// "Cancel Event" offered instead of deleting an event people are going to.
            case cancelEvent
        }

        public enum ConfirmEvent: Equatable, Sendable {
            /// Send these details as the event's new ones.
            case save(EventDetails)
            /// Cancel the event, for good.
            case cancel
        }

        @CasePathable
        public enum Delegate: Equatable {
            /// A signed `comment`, `reaction`, `retract`, `rsvp` or `eventEdit` record in the post's scope.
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
    @Dependency(\.calendar) var calendar
    @Dependency(\.continuousClock) var clock

    /// How long "Cancel this event?" waits for the delete dialog to finish closing.
    public static let afterDialogDelay: Duration = .milliseconds(500)

    enum CancelID { case cancelEventAlert }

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
                if isPost, othersGoing(state) {
                    state.confirmDelete = Self.deleteEventDialog(state.item.id)
                    return .none
                }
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

            case .confirmDelete(.presented(.cancelEvent)):
                // The same "can't be undone" question as the page's own "Cancel event", asked once
                // the dialog has gone: presenting it in the same step lands while the dialog is
                // still closing.
                guard state.canChangeEvent else { return .none }
                return .run { [clock] send in
                    try await clock.sleep(for: Self.afterDialogDelay)
                    await send(.cancelEventAlertDue)
                }
                .cancellable(id: CancelID.cancelEventAlert, cancelInFlight: true)

            case .cancelEventAlertDue:
                guard state.canChangeEvent else { return .none }
                state.confirmEvent = Self.cancelEventAlert
                return .none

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

            case let .answerTapped(post, answer):
                guard post == state.item.id, state.item.event != nil else { return .none }
                switch EventAnswering.answer(answer, to: state.item, me: state.me, people: state.people,
                                             openGroups: state.openGroups, agreed: state.publicAnswersAgreed,
                                             now: now, calendar: calendar) {
                case .refused:
                    return .none
                case let .ask(alert):
                    state.publicAnswerAlert = alert
                    return .none
                case let .send(body):
                    return publish(body, kind: .rsvp, &state)
                }

            case let .publicAnswerAlert(.presented(.answer(post, answer))):
                guard post == state.item.id else { return .none }
                state.$publicAnswersAgreed.withLock { $0 = true }
                guard let body = EventAnswering.confirmed(answer, to: state.item, now: now, calendar: calendar)
                else { return .none }
                return publish(body, kind: .rsvp, &state)

            case .publicAnswerAlert:
                return .none

            case .editEventTapped:
                guard state.canChangeEvent, let event = state.item.event else { return .none }
                state.eventEdit = EventDraft(event.details)
                state.error = nil
                return .none

            case .eventEditSaveTapped:
                guard state.canChangeEvent, let event = state.item.event, let draft = state.eventEdit else {
                    return .none
                }
                guard let details = draft.details else {
                    state.error = ComposerFeature.invalidEventMessage
                    return .none
                }
                state.error = nil
                guard details != event.details else {
                    // Nothing changed: nothing to tell anyone.
                    state.eventEdit = nil
                    return .none
                }
                state.confirmEvent = Self.saveEditAlert(details)
                return .none

            case .eventEditDismissed:
                state.eventEdit = nil
                state.error = nil
                return .none

            case .cancelEventTapped:
                guard state.canChangeEvent else { return .none }
                state.confirmEvent = Self.cancelEventAlert
                return .none

            case let .confirmEvent(.presented(.save(details))):
                guard state.canChangeEvent, details.isValid else { return .none }
                state.eventEdit = nil
                return publish(EventEditBody(post: state.item.id, event: details, cancelled: false),
                               kind: .eventEdit, &state)

            case .confirmEvent(.presented(.cancel)):
                return publishCancel(&state)

            case .confirmEvent:
                return .none

            case .delegate:
                return .none
            }
        }
        .ifLet(\.$confirmDelete, action: \.confirmDelete)
        .ifLet(\.$publicAnswerAlert, action: \.publicAnswerAlert)
        .ifLet(\.$confirmEvent, action: \.confirmEvent)
    }

    static func saveEditAlert(_ details: EventDetails) -> AlertState<Action.ConfirmEvent> {
        AlertState {
            TextState("Change this event?")
        } actions: {
            ButtonState(action: .save(details)) {
                TextState("Save")
            }
            ButtonState(role: .cancel) {
                TextState("Keep Editing")
            }
        } message: {
            TextState("Everyone going will be told.")
        }
    }

    static let cancelEventAlert = AlertState<Action.ConfirmEvent> {
        TextState("Cancel this event?")
    } actions: {
        ButtonState(role: .destructive, action: .cancel) {
            TextState("Cancel Event")
        }
        ButtonState(role: .cancel) {
            TextState("Keep Event")
        }
    } message: {
        TextState("It stays, marked Cancelled, and everyone going is told. This can't be undone.")
    }

    static func deleteEventDialog(_ post: RecordID) -> ConfirmationDialogState<Action.ConfirmDelete> {
        ConfirmationDialogState {
            TextState("Delete this event?")
        } actions: {
            ButtonState(action: .cancelEvent) {
                TextState("Cancel Event")
            }
            ButtonState(role: .destructive, action: .delete(post)) {
                TextState("Delete")
            }
            ButtonState(role: .cancel) {
                TextState("Keep")
            }
        } message: {
            TextState("People are going. Cancelling tells them; deleting removes it without a word.")
        }
    }

    /// My event, not cancelled and not over, that someone besides me is going to. Reads the
    /// calendar only for an event.
    private func othersGoing(_ state: State) -> Bool {
        guard let event = state.item.event, event.going.contains(where: { $0 != state.me }) else { return false }
        return EventAnswering.isOpen(event, now: now, calendar: calendar)
    }

    /// Cancels my event: its current details, `cancelled`. Nothing once it is cancelled.
    private func publishCancel(_ state: inout State) -> Effect<Action> {
        guard state.canChangeEvent, let event = state.item.event else { return .none }
        state.eventEdit = nil
        return publish(EventEditBody(post: state.item.id, event: event.details, cancelled: true),
                       kind: .eventEdit, &state)
    }

    private func publish<Body: Codable & Equatable & Sendable>(_ body: Body, kind: RecordKind,
                                                               _ state: inout State) -> Effect<Action> {
        guard let envelope = sign(body, kind: kind, in: state.item.scope) else {
            state.error = Self.signingFailedMessage
            return .none
        }
        return .send(.delegate(.publish(envelope)))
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

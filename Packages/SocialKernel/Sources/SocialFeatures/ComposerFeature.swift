import Foundation
import ComposableArchitecture
import SocialKernel
import SocialNotify
import SocialStore

/// One entry in the composer's audience menu.
public struct AudienceChoice: Equatable, Sendable, Identifiable {
    /// The scope's wire form.
    public var id: String { scope.wire }
    public var scope: SocialKernel.Scope
    public var label: String

    public init(scope: SocialKernel.Scope, label: String) {
        self.scope = scope
        self.label = label
    }
}

/// An event as it is being typed: in the composer's "Event" form, and in the host's "Edit event".
/// Only `details` (the trimmed, checked `EventDetails`) is ever sent, never these raw fields.
public struct EventDraft: Equatable, Sendable {
    public var title: String
    public var start: Date
    /// nil: no end time (the event is over at the end of the day it starts).
    public var end: Date?
    /// Empty: no place.
    public var place: String

    public init(title: String = "", start: Date, end: Date? = nil, place: String = "") {
        self.title = title
        self.start = start
        self.end = end
        self.place = place
    }

    /// The draft of details already sent (the host's "Edit event").
    public init(_ details: EventDetails) {
        title = details.title
        start = Date(timeIntervalSince1970: TimeInterval(details.start))
        end = details.end.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        place = details.place ?? ""
    }

    /// What would be sent: `EventDetails.valid` of these fields (times in whole Unix seconds,
    /// rounded down), or nil while they break a limit.
    public var details: EventDetails? {
        EventDetails.valid(title: title, start: Self.seconds(start), end: end.map(Self.seconds), place: place)
    }

    public var isValid: Bool { details != nil }

    public static func seconds(_ date: Date) -> UInt64 {
        UInt64(max(0, date.timeIntervalSince1970.rounded(.down)))
    }

    /// The first whole hour strictly after `now` in `calendar` (at 4:00 sharp, 5:00).
    public static func nextWholeHour(after now: Date, in calendar: Calendar) -> Date {
        calendar.nextDate(after: now, matching: DateComponents(minute: 0, second: 0, nanosecond: 0),
                          matchingPolicy: .nextTime)
            ?? now.addingTimeInterval(3_600)
    }
}

/// The "What's on your mind?" box: text, audience, and the live one-packet note.
///
/// Posting trims the text, checks it is 1 to 5,000 characters, signs a `post` record in the chosen
/// audience and hands it up as `delegate(.publish)`. It stores and sends nothing itself.
///
/// The audience is deliberately sticky: after posting it stays what I last picked, for the rest of
/// the session (posting clears only the text and photos). A launch starts at Friends (`init`), and
/// losing the picked group (left, deleted) falls back to Friends.
///
/// Photos: the screen hands in the picked files (`photosPicked`); each is turned into its tiers by
/// `PhotoEncoder` and joins `photos` in pick order, up to `MediaLimits.maxPhotos` in all. A post
/// with photos may have no text. Posting one first stores every tier in the `BlobStore` as mine,
/// under the post's id, and only then hands the post up: by the time anyone can pull the post,
/// this phone can serve its photos.
///
/// Event: "Event" (`eventTapped`) adds a draft whose start is the next whole hour; the post then
/// carries `EventDraft.details` and its text (the description) may be empty. A draft that breaks a
/// limit keeps Post disabled. The draft is kept through `postFailed` and cleared by posting, as
/// photos are. An event that has already started may be posted.
@Reducer
public struct ComposerFeature {
    /// One picked photo, encoded and waiting to be posted.
    public struct Draft: Equatable, Identifiable, Sendable {
        public var id: UUID
        public var encoded: EncodedPhoto

        public init(id: UUID, encoded: EncodedPhoto) {
            self.id = id
            self.encoded = encoded
        }
    }

    @ObservableState
    public struct State: Equatable {
        public var me: IdentityHash
        public var text: String
        public var audience: SocialKernel.Scope
        /// Public, Friends, then each group circle the parent passed in.
        public var choices: [AudienceChoice]
        /// Whether the post as typed (trimmed) fits one packet and so travels inline. Never with a photo.
        public var fitsOnePacket: Bool
        /// Set inside a group: the audience is that circle and there is no menu.
        public var fixedAudience: SocialKernel.Scope?
        public var error: String?
        /// The photos ready to post, in the order I picked them.
        public var photos: IdentifiedArrayOf<Draft> = []
        /// Why a pick was dropped ("You can add up to 10 photos.", "One photo couldn't be read.").
        public var photoError: String?
        /// Every pick that holds a place, in pick order: the ones in `photos` and the ones still
        /// being encoded. This is what counts against the limit.
        public var photoOrder: [UUID] = []
        /// The tiers of a photo post are being stored; the post goes up when they are.
        public var isPosting = false
        /// The event this post will be, if "Event" was tapped; nil for an ordinary post.
        public var event: EventDraft?

        public init(me: IdentityHash, text: String = "", groups: [Circle] = [],
                    fixedAudience: SocialKernel.Scope? = nil) {
            self.me = me
            self.text = text
            self.fixedAudience = fixedAudience
            choices = Self.choices(me: me, groups: groups)
            audience = fixedAudience ?? .circle(FriendsCircle.id(of: me))
            // Recomputed with the real signer and clock on the first edit.
            fitsOnePacket = true
            error = nil
        }

        static func choices(me: IdentityHash, groups: [Circle]) -> [AudienceChoice] {
            [
                AudienceChoice(scope: .publicLog(me), label: "Public"),
                AudienceChoice(scope: .circle(FriendsCircle.id(of: me)), label: FriendsCircle.name),
            ] + groups
                .filter { ($0.kind == .group || $0.kind == .open) && !$0.dissolved }
                .sorted { $0.name != $1.name ? $0.name < $1.name : $0.id < $1.id }
                .map { AudienceChoice(scope: .circle($0.id), label: label(of: $0)) }
        }

        /// A private group's name, or "<Name> (public)" for a public group.
        public static func label(of group: Circle) -> String {
            group.kind == .open ? "\(group.name) (public)" : group.name
        }

        /// The label of the current audience.
        public var audienceLabel: String {
            choices.first { $0.scope == audience }?.label ?? FriendsCircle.name
        }

        /// Picks still being encoded.
        public var encodingCount: Int { photoOrder.count - photos.count }

        /// True when there is something postable: text of a postable length, or at least one photo
        /// or an event with no text or text of a postable length; an event draft, if any, is valid;
        /// and no pick is still being encoded and no post is on its way. (`PostBody.isValid`; the
        /// photo count is held to the limit as they are picked, and checked again on Post.)
        public var canPost: Bool {
            guard !isPosting, encodingCount == 0 else { return false }
            if let event, !event.isValid { return false }
            guard photos.allSatisfy(\.encoded.item.isValid) else { return false }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return !photos.isEmpty || event != nil }
            return PostBody.textLimit.contains(trimmed.count)
        }
    }

    public enum Action: BindableAction {
        case binding(BindingAction<State>)
        case audienceSelected(SocialKernel.Scope)
        /// The group circles I belong to changed.
        case groupsChanged([Circle])
        case postTapped
        /// Image files chosen in the photo picker, in pick order.
        case photosPicked([Data])
        /// One pick came back from the encoder; nil when it could not be read as an image.
        case photoEncoded(UUID, EncodedPhoto?)
        case removePhotoTapped(UUID)
        /// "Event": make this post an event, starting at the next whole hour. Nothing if it is one.
        case eventTapped
        /// Take the event off: the post goes back to an ordinary one.
        case removeEventTapped
        /// A photo post's tiers are all stored: clear the composer and hand the post up.
        case posted(RecordEnvelope)
        /// A photo post's tiers could not be stored: nothing is published, the drafts stay.
        case postFailed
        case delegate(Delegate)

        @CasePathable
        public enum Delegate: Equatable {
            /// A signed `post` record, to store and send.
            case publish(RecordEnvelope)
        }
    }

    public static let invalidTextMessage = "Write 1 to 5,000 characters."
    public static let signingFailedMessage = "The post could not be signed."
    public static let unreadablePhotoMessage = "One photo couldn't be read."
    public static let stillEncodingMessage = "Your photos are still being prepared."
    public static let photoStoreFailedMessage = "The photos could not be saved. Try again."
    public static let invalidEventMessage =
        "An event needs a title of up to 80 characters, a place of up to 120, and an end after its start."

    /// "You can add up to 10 photos."
    public static func tooManyPhotosMessage(_ limit: Int) -> String {
        "You can add up to \(limit) photos."
    }

    @Dependency(\.signer) var signer
    @Dependency(\.date.now) var now
    @Dependency(\.uuid) var uuid
    @Dependency(\.photoEncoder) var photoEncoder
    @Dependency(\.blobStore) var blobStore
    @Dependency(\.mediaLimits) var mediaLimits
    @Dependency(\.calendar) var calendar

    private struct MissingTier: Error {}

    public init() {}

    public var body: some ReducerOf<Self> {
        BindingReducer()
        Reduce { state, action in
            switch action {
            case .binding:
                state.error = nil
                refit(&state)
                return .none

            case let .audienceSelected(scope):
                guard state.fixedAudience == nil, state.choices.contains(where: { $0.scope == scope }) else {
                    return .none
                }
                state.audience = scope
                refit(&state)
                return .none

            case let .groupsChanged(groups):
                state.choices = State.choices(me: state.me, groups: groups)
                if state.fixedAudience == nil, !state.choices.contains(where: { $0.scope == state.audience }) {
                    state.audience = .circle(FriendsCircle.id(of: state.me))
                }
                refit(&state)
                return .none

            case .postTapped:
                guard !state.isPosting else { return .none }
                guard state.encodingCount == 0 else {
                    state.error = Self.stillEncodingMessage
                    return .none
                }
                let drafts = Array(state.photos)
                let media = drafts.map(\.encoded.item)
                var event: EventDetails?
                if let draft = state.event {
                    guard let details = draft.details else {
                        state.error = Self.invalidEventMessage
                        return .none
                    }
                    event = details
                }
                guard PostBody.isValid(text: state.text, media: media, event: event, limits: mediaLimits) else {
                    state.error = Self.invalidTextMessage
                    return .none
                }
                let text = state.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let envelope = sign(text, media: media, event: event, in: state.audience) else {
                    state.error = Self.signingFailedMessage
                    return .none
                }
                state.error = nil
                guard !drafts.isEmpty else {
                    state.text = ""
                    state.event = nil
                    state.fitsOnePacket = true
                    return .send(.delegate(.publish(envelope)))
                }
                // Every tier is stored, as mine and under this post, before the post goes anywhere.
                state.isPosting = true
                let me = state.me
                return .run { [blobStore] send in
                    for draft in drafts {
                        for tier in draft.encoded.item.tiers {
                            guard let bytes = draft.encoded.blobs[tier.hash] else { throw MissingTier() }
                            let id = try await blobStore.put(bytes, tier.name, envelope.id, me, true)
                            guard id == tier.hash else { throw MissingTier() }
                        }
                    }
                    await send(.posted(envelope))
                } catch: { _, send in
                    await send(.postFailed)
                }

            case let .photosPicked(sources):
                guard !sources.isEmpty else { return .none }
                state.error = nil
                state.photoError = nil
                let limits = mediaLimits
                let room = max(0, limits.maxPhotos - state.photoOrder.count)
                if sources.count > room {
                    state.photoError = Self.tooManyPhotosMessage(limits.maxPhotos)
                }
                let taken = sources.prefix(room).map { (id: uuid(), source: $0) }
                guard !taken.isEmpty else { return .none }
                state.photoOrder.append(contentsOf: taken.map(\.id))
                return .run { [photoEncoder] send in
                    for pick in taken {
                        await send(.photoEncoded(pick.id, await photoEncoder.encode(pick.source, limits)))
                    }
                }

            case let .photoEncoded(id, encoded):
                // Removed while it was being encoded: nothing to place.
                guard let place = state.photoOrder.firstIndex(of: id), state.photos[id: id] == nil else {
                    return .none
                }
                guard let encoded, encoded.item.isValid else {
                    state.photoOrder.remove(at: place)
                    state.photoError = Self.unreadablePhotoMessage
                    return .none
                }
                // Pick order, whichever finished first: after every draft picked before this one.
                let earlier = Set(state.photoOrder[..<place])
                let index = state.photos.ids.filter { earlier.contains($0) }.count
                state.photos.insert(Draft(id: id, encoded: encoded), at: index)
                refit(&state)
                return .none

            case let .removePhotoTapped(id):
                guard !state.isPosting else { return .none }
                state.photoOrder.removeAll { $0 == id }
                state.photos.remove(id: id)
                state.photoError = nil
                refit(&state)
                return .none

            case .eventTapped:
                // Not while a post is on its way: posting it would clear the new draft unsent.
                guard !state.isPosting, state.event == nil else { return .none }
                state.event = EventDraft(start: EventDraft.nextWholeHour(after: now, in: calendar))
                state.error = nil
                refit(&state)
                return .none

            case .removeEventTapped:
                guard !state.isPosting, state.event != nil else { return .none }
                state.event = nil
                state.error = nil
                refit(&state)
                return .none

            case let .posted(envelope):
                state.isPosting = false
                state.text = ""
                state.event = nil
                state.photos = []
                state.photoOrder = []
                state.photoError = nil
                state.error = nil
                state.fitsOnePacket = true
                return .send(.delegate(.publish(envelope)))

            case .postFailed:
                state.isPosting = false
                state.error = Self.photoStoreFailedMessage
                return .none

            case .delegate:
                return .none
            }
        }
    }

    private var nowMillis: UInt64 { UInt64(max(0, now.timeIntervalSince1970 * 1000)) }

    private func sign(_ text: String, media: [MediaItem] = [], event: EventDetails? = nil,
                      in scope: SocialKernel.Scope) -> RecordEnvelope? {
        guard let record = try? signer.sign(PostBody(text: text, media: media, event: event), kind: .post,
                                            scope: scope, issuedAt: nowMillis)
        else { return nil }
        return RecordEnvelope(record)
    }

    private func refit(_ state: inout State) {
        // A photo post is always more than one packet.
        guard state.photos.isEmpty else {
            state.fitsOnePacket = false
            return
        }
        let trimmed = state.text.trimmingCharacters(in: .whitespacesAndNewlines)
        // The event counts as typed; one that breaks a limit counts as nothing yet (Post is off).
        let event = state.event?.details
        // Nothing to send yet: say the reassuring thing.
        guard !trimmed.isEmpty || event != nil else {
            state.fitsOnePacket = true
            return
        }
        guard trimmed.count <= PostBody.textLimit.upperBound,
              let envelope = sign(trimmed, event: event, in: state.audience)
        else {
            state.fitsOnePacket = false
            return
        }
        state.fitsOnePacket = Self.fitsOnePacket(envelope)
    }

    /// The live client's inline/nudge decision: the record travels whole in one packet.
    public static func fitsOnePacket(_ record: RecordEnvelope) -> Bool {
        SyncPacket.inline(recordJSON: record.bytes)
            .encoded(signingWith: { _ in Data(count: 64) }, recipientSyncHash: Data(count: 16)) != nil
    }
}

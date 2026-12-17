import Foundation
import SocialNotify

/// A post as the feed shows it.
public struct FeedItem: Equatable, Sendable, Identifiable {
    public var id: RecordID
    public var author: IdentityHash
    public var scope: Scope
    public var text: String
    /// `min(issuedAt, receivedAt)`: a clock running ahead cannot pin a post to the top.
    public var sortTime: UInt64
    /// Oldest first.
    public var comments: [FeedComment]
    /// Emoji to the number of people whose current reaction it is.
    public var reactions: [String: Int]
    /// My current reaction, if any.
    public var myReaction: String?
    /// The post's photos, in the order the author picked them. Empty for a text post, and for a
    /// post whose photos were not valid (see `FeedFold`).
    public var media: [MediaItem]
    /// The event this post is, with its answers and changes; nil for an ordinary post.
    public var event: FeedEvent?

    public init(
        id: RecordID, author: IdentityHash, scope: Scope, text: String, sortTime: UInt64,
        comments: [FeedComment] = [], reactions: [String: Int] = [:], myReaction: String? = nil,
        media: [MediaItem] = [], event: FeedEvent? = nil
    ) {
        self.id = id
        self.author = author
        self.scope = scope
        self.text = text
        self.sortTime = sortTime
        self.comments = comments
        self.reactions = reactions
        self.myReaction = myReaction
        self.media = media
        self.event = event
    }
}

public struct FeedComment: Equatable, Sendable, Identifiable {
    public var id: RecordID
    public var author: IdentityHash
    public var text: String
    /// `min(issuedAt, receivedAt)`.
    public var time: UInt64

    public init(id: RecordID, author: IdentityHash, text: String, time: UInt64) {
        self.id = id
        self.author = author
        self.text = text
        self.time = time
    }
}

/// The feed, folded from stored `post`, `comment`, `reaction`, `rsvp`, `eventEdit` and `retract` records.
///
/// - Only records in a scope `canRead` accepts count; the rest are dropped first.
/// - A `retract` removes its target only if the retract's author is the target's author and both
///   are in the same scope. A retracted post takes its comments and reactions with it.
/// - A comment or reaction attaches to its post only when it is in the post's scope. One that
///   arrives before its post attaches once the post is in `records`.
/// - A reaction whose emoji is neither empty nor `ReactionBody.isValidEmoji` is left out entirely.
/// - Reactions: per author and post, the latest by `issuedAt` (ties: larger id) wins; an empty
///   emoji removes it. Retracting a reaction removes that record, so an earlier one by the same
///   author becomes the latest.
/// - Order: descending `min(issuedAt, receivedAt)`, ties by descending record id. Comments
///   ascending by the same clamped time, ties by ascending id.
/// - A record id seen twice counts once, with the earlier `receivedAt`.
/// - Photos: a post carries its `media` when every photo is valid (`MediaItem.isValid`) and there
///   are at most `maxPhotos`. Otherwise the photos are left out: the post shows as text when it
///   has text, and is dropped when it has none.
/// - Events: a post carries its `event` when it is valid (`EventDetails.isValid`, judged as sent,
///   not tidied). Otherwise the event is left out, as invalid photos are: the post shows with its
///   text or valid photos, and is dropped when it has neither.
/// - An `rsvp` or `eventEdit` counts only in its post's scope and when the post has an event. One
///   that arrives before its post counts once the post is in `records`.
/// - Answers (`rsvp`): per person, the latest by `(issuedAt, id)`, as for reactions; `none` takes
///   the answer back. `going` and `cantGo` list people by that answer's `(issuedAt, id)`.
/// - Changes (`eventEdit`): only the post's own author's, and only valid ones (`isValid`; an
///   invalid one is ignored whole, its `cancelled` too). The details are the latest change's by
///   `(issuedAt, id)`, or the post's with none. Any counted change with `cancelled` cancels it for
///   good: retracting that change takes its details away but leaves the event cancelled.
///   Retracting any other change removes it, as for any record.
/// - `changedSinceMyAnswer`: my answer is `going`, I am not the host, and some change whose start,
///   end or place differs from the details before it (in `(issuedAt, id)` order) reached this
///   phone after my answer: its `max(issuedAt, receivedAt)` is later than my answer's `issuedAt`.
///   So a change made before my answer but delivered after it flags. Only my own flag depends on
///   when records reached this phone, so it need not agree with other phones.
public enum FeedFold {
    /// What orders answers, reactions and changes: the later `issuedAt`, ties by the larger id.
    typealias Stamp = (issuedAt: UInt64, id: RecordID)

    /// A reaction, answer or change aimed at a post, with what makes it the latest.
    struct Aimed<Value> {
        var post: RecordID
        var scope: Scope
        var author: IdentityHash
        var value: Value
        var issuedAt: UInt64
        var id: RecordID
        /// When this phone first got it.
        var receivedAt: UInt64
        var stamp: Stamp { (issuedAt, id) }
    }

    /// Per post and author, the entry with the greatest `(issuedAt, id)`, among those in a known
    /// post's scope.
    static func latestPerAuthor<Value>(_ entries: [Aimed<Value>], posts: [RecordID: FeedItem])
        -> [RecordID: [IdentityHash: Aimed<Value>]] {
        var latest: [RecordID: [IdentityHash: Aimed<Value>]] = [:]
        for entry in entries {
            guard posts[entry.post]?.scope == entry.scope else { continue }
            if let current = latest[entry.post]?[entry.author], current.stamp >= entry.stamp { continue }
            latest[entry.post, default: [:]][entry.author] = entry
        }
        return latest
    }

    public static func items(
        me: IdentityHash,
        records: [(RecordEnvelope, receivedAt: UInt64)],
        maxPhotos: Int = MediaLimits.standard.maxPhotos,
        canRead: (Scope) -> Bool
    ) -> [FeedItem] {
        var byID: [RecordID: (envelope: RecordEnvelope, receivedAt: UInt64)] = [:]
        for (envelope, receivedAt) in records where canRead(envelope.scope) {
            if let seen = byID[envelope.id], seen.receivedAt <= receivedAt { continue }
            byID[envelope.id] = (envelope, receivedAt)
        }

        // Retracts first: a target is removed when its own author retracted it in its scope.
        var retractsByTarget: [RecordID: [RecordEnvelope]] = [:]
        for (envelope, _) in byID.values where envelope.kind == .retract {
            guard let record = envelope.decode(RetractBody.self) else { continue }
            retractsByTarget[record.body.target, default: []].append(envelope)
        }
        func isRetracted(_ target: RecordEnvelope) -> Bool {
            retractsByTarget[target.id]?.contains {
                $0.author == target.author && $0.scope == target.scope
            } ?? false
        }

        var posts: [RecordID: FeedItem] = [:]
        var comments: [(post: RecordID, scope: Scope, comment: FeedComment)] = []
        var reactions: [Aimed<String>] = []
        var answers: [Aimed<RSVPBody.Answer>] = []
        var changes: [Aimed<EventEditBody>] = []
        // Cancelling is final: a cancelling change its author retracted still cancels, though its
        // details no longer count.
        var retractedCancels: [Aimed<EventEditBody>] = []

        for (envelope, receivedAt) in byID.values {
            let time = min(envelope.issuedAt, receivedAt)
            func aimed<Value>(at post: RecordID, _ value: Value) -> Aimed<Value> {
                Aimed(post: post, scope: envelope.scope, author: envelope.author, value: value,
                      issuedAt: envelope.issuedAt, id: envelope.id, receivedAt: receivedAt)
            }
            if isRetracted(envelope) {
                if envelope.kind == .eventEdit, let record = envelope.decode(EventEditBody.self),
                   record.body.cancelled {
                    retractedCancels.append(aimed(at: record.body.post, record.body))
                }
                continue
            }
            switch envelope.kind {
            case .post:
                guard let record = envelope.decode(PostBody.self) else { continue }
                var media = record.body.media
                let mediaBroken = media.count > maxPhotos || !media.allSatisfy(\.isValid)
                if mediaBroken { media = [] }
                var details = record.body.event
                let eventBroken = details.map { !$0.isValid } ?? false
                if eventBroken { details = nil }
                // Photos or an event I cannot trust: the words and whatever else is valid still
                // count; a post of nothing else does not.
                if mediaBroken || eventBroken, media.isEmpty, details == nil,
                   record.body.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    continue
                }
                posts[envelope.id] = FeedItem(
                    id: envelope.id, author: envelope.author, scope: envelope.scope,
                    text: record.body.text, sortTime: time, media: media,
                    event: details.map { FeedEvent(details: $0) })
            case .comment:
                guard let record = envelope.decode(CommentBody.self) else { continue }
                comments.append((record.body.post, envelope.scope, FeedComment(
                    id: envelope.id, author: envelope.author, text: record.body.text, time: time)))
            case .reaction:
                guard let record = envelope.decode(ReactionBody.self) else { continue }
                // Neither empty (a removal) nor one emoji: as if it never arrived, so the author's
                // earlier reaction stands.
                let emoji = record.body.emoji
                guard emoji.isEmpty || ReactionBody.isValidEmoji(emoji) else { continue }
                reactions.append(aimed(at: record.body.target, emoji))
            case .rsvp:
                // An answer that does not decode (say, one this version does not know) is as if it
                // never arrived, so the person's earlier answer stands.
                guard let record = envelope.decode(RSVPBody.self) else { continue }
                answers.append(aimed(at: record.body.post, record.body.answer))
            case .eventEdit:
                guard let record = envelope.decode(EventEditBody.self) else { continue }
                changes.append(aimed(at: record.body.post, record.body))
            default:
                continue
            }
        }

        for entry in comments {
            guard posts[entry.post]?.scope == entry.scope else { continue }
            posts[entry.post]?.comments.append(entry.comment)
        }

        for (post, byAuthor) in latestPerAuthor(reactions, posts: posts) {
            for (author, reaction) in byAuthor where !reaction.value.isEmpty {
                posts[post]?.reactions[reaction.value, default: 0] += 1
                if author == me { posts[post]?.myReaction = reaction.value }
            }
        }

        // Events. A change counts only from the post's author, in its scope, and when valid.
        func counts(_ change: Aimed<EventEditBody>) -> Bool {
            guard let post = posts[change.post] else { return false }
            return post.scope == change.scope && post.author == change.author && change.value.event.isValid
        }
        var changesByPost: [RecordID: [Aimed<EventEditBody>]] = [:]
        for change in changes where counts(change) {
            changesByPost[change.post, default: []].append(change)
        }
        let cancelledForGood = Set(retractedCancels.filter(counts).map(\.post))
        let latestAnswers = latestPerAuthor(answers, posts: posts)
        for (id, post) in posts {
            guard var event = post.event else { continue }
            if cancelledForGood.contains(id) { event.cancelled = true }
            // The details before each change decide whether it moved the time or place. A move
            // counts against my answer from when it reached this phone, so one made before my
            // answer but delivered after it still flags.
            var lastMoveReachedMe: UInt64?
            for change in (changesByPost[id] ?? []).sorted(by: { $0.stamp < $1.stamp }) {
                let next = change.value.event
                if next.start != event.details.start || next.end != event.details.end
                    || next.place != event.details.place {
                    let reached = max(change.issuedAt, change.receivedAt)
                    lastMoveReachedMe = max(lastMoveReachedMe ?? reached, reached)
                }
                event.details = next
                if change.value.cancelled { event.cancelled = true }
            }
            let byAuthor = latestAnswers[id] ?? [:]
            let inOrder = byAuthor.values.sorted { $0.stamp < $1.stamp }
            event.going = inOrder.filter { $0.value == .going }.map(\.author)
            event.cantGo = inOrder.filter { $0.value == .cantGo }.map(\.author)
            if let mine = byAuthor[me] {
                event.myAnswer = mine.value
                if mine.value == .going, me != post.author, let lastMoveReachedMe,
                   lastMoveReachedMe > mine.issuedAt {
                    event.changedSinceMyAnswer = true
                }
            }
            posts[id]?.event = event
        }

        return posts.values
            .map { item in
                var item = item
                item.comments.sort { $0.time != $1.time ? $0.time < $1.time : $0.id < $1.id }
                return item
            }
            .sorted { $0.sortTime != $1.sortTime ? $0.sortTime > $1.sortTime : $0.id > $1.id }
    }

    /// `items` without other people's posts and comments that contain a hidden word. Mine stay.
    /// A post's event counts as its words too: its current title and place, each on its own.
    public static func hiding(_ words: HiddenWords, me: IdentityHash, in items: [FeedItem]) -> [FeedItem] {
        guard !words.isEmpty else { return items }
        return items.compactMap { item in
            let texts = [item.text, item.event?.details.title, item.event?.details.place].compactMap { $0 }
            guard item.author == me || !texts.contains(where: words.match) else { return nil }
            var item = item
            item.comments.removeAll { $0.author != me && words.match($0.text) }
            return item
        }
    }

    /// The events still to come or under way: posts with an event that is not cancelled and not
    /// over at `now` (`EventDetails.over(in:)` in `calendar`), soonest start first, ties by id.
    public static func upcoming(in items: [FeedItem], now: Date, calendar: Calendar) -> [FeedItem] {
        items
            .compactMap { item -> (start: UInt64, item: FeedItem)? in
                guard let event = item.event, !event.cancelled,
                      now < event.details.over(in: calendar) else { return nil }
                return (event.details.start, item)
            }
            .sorted { $0.start != $1.start ? $0.start < $1.start : $0.item.id < $1.item.id }
            .map(\.item)
    }

    /// The person's own posts, in feed order.
    public static func timeline(of person: IdentityHash, in items: [FeedItem]) -> [FeedItem] {
        items.filter { $0.author == person }
    }

    /// The posts whose screen-size photos a screen showing `visible` should have: the photo posts
    /// among `visible`, in the order of `items`, then the next `prefetchBelow` photo posts below
    /// the lowest of them. Text posts never count, and with no photo post visible nothing does.
    public static func photoPosts(visible: Set<RecordID>, in items: [FeedItem], prefetchBelow: Int) -> [RecordID] {
        var onScreen: [RecordID] = []
        var ahead: [RecordID] = []
        for item in items where !item.media.isEmpty {
            if visible.contains(item.id) {
                onScreen.append(item.id)
                // Only what lies below the lowest visible photo post is fetched ahead.
                ahead = []
            } else if !onScreen.isEmpty, ahead.count < prefetchBelow {
                ahead.append(item.id)
            }
        }
        return onScreen + ahead
    }
}

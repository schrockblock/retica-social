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

/// The feed, folded from stored `post`, `comment`, `reaction` and `retract` records.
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
public enum FeedFold {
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
        struct Reaction { var post: RecordID; var scope: Scope; var author: IdentityHash; var emoji: String; var issuedAt: UInt64; var id: RecordID }
        var reactions: [Reaction] = []

        for (envelope, receivedAt) in byID.values where !isRetracted(envelope) {
            let time = min(envelope.issuedAt, receivedAt)
            switch envelope.kind {
            case .post:
                guard let record = envelope.decode(PostBody.self) else { continue }
                var media = record.body.media
                if media.count > maxPhotos || !media.allSatisfy(\.isValid) {
                    // Photos I cannot trust: the words still count, a post of nothing else does not.
                    guard !record.body.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                    media = []
                }
                posts[envelope.id] = FeedItem(
                    id: envelope.id, author: envelope.author, scope: envelope.scope,
                    text: record.body.text, sortTime: time, media: media)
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
                reactions.append(Reaction(
                    post: record.body.target, scope: envelope.scope, author: envelope.author,
                    emoji: record.body.emoji, issuedAt: envelope.issuedAt, id: envelope.id))
            default:
                continue
            }
        }

        for entry in comments {
            guard posts[entry.post]?.scope == entry.scope else { continue }
            posts[entry.post]?.comments.append(entry.comment)
        }

        var latest: [RecordID: [IdentityHash: Reaction]] = [:]
        for reaction in reactions {
            guard posts[reaction.post]?.scope == reaction.scope else { continue }
            if let current = latest[reaction.post]?[reaction.author],
               (current.issuedAt, current.id) >= (reaction.issuedAt, reaction.id) {
                continue
            }
            latest[reaction.post, default: [:]][reaction.author] = reaction
        }
        for (post, byAuthor) in latest {
            for (author, reaction) in byAuthor where !reaction.emoji.isEmpty {
                posts[post]?.reactions[reaction.emoji, default: 0] += 1
                if author == me { posts[post]?.myReaction = reaction.emoji }
            }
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
    public static func hiding(_ words: HiddenWords, me: IdentityHash, in items: [FeedItem]) -> [FeedItem] {
        guard !words.isEmpty else { return items }
        return items.compactMap { item in
            guard item.author == me || !words.match(item.text) else { return nil }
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

import Foundation
import CryptoKit

/// Body of a `friendRequest` record, in `Scope.direct(author, to)`.
public struct FriendRequestBody: Codable, Equatable, Sendable {
    public var to: IdentityHash
    /// At most `noteLimit` characters (checked by whoever composes the request).
    public var note: String

    public init(to: IdentityHash, note: String = "") {
        self.to = to
        self.note = note
    }

    public static let noteLimit = 140

    /// The trimmed note, or nil if it is longer than `noteLimit` characters.
    public static func validNote(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= noteLimit else { return nil }
        return trimmed
    }
}

/// Body of a `friendAccept` record, in `Scope.direct(author, to)`.
public struct FriendAcceptBody: Codable, Equatable, Sendable {
    public var to: IdentityHash
    public init(to: IdentityHash) { self.to = to }
}

/// Body of an `unfriend` record, in `Scope.direct(author, to)`.
public struct UnfriendBody: Codable, Equatable, Sendable {
    public var to: IdentityHash
    public init(to: IdentityHash) { self.to = to }
}

/// My friendships, folded from the `friendRequest`, `friendAccept` and `unfriend` records of every
/// `direct` scope I am a party to.
///
/// Per pair, over the pair's records ordered by `issuedAt` then id:
/// - a request from each side, or a request then an accept from the other side, gives `friends`;
/// - an accept whose target had not requested (since the last unfriend) gives nothing;
/// - an `unfriend` from either side resets the pair to `none`, so every earlier record (a stale
///   accept replayed later included, since it sorts before the unfriend) no longer counts.
///
/// A record is ignored unless it is in `direct(me, other)`, its author is one of the two parties,
/// its body's `to` is the other party, and its body decodes as the type its kind names.
public struct FriendBook: Equatable, Sendable {
    public enum Status: Equatable, Sendable { case none, requestedByMe, requestedByThem, friends }

    public let me: IdentityHash
    private var statuses: [IdentityHash: Status]

    /// Mutual friends.
    public var friends: Set<IdentityHash>
    /// People whose request to me is pending, newest request first.
    public var incoming: [IdentityHash]
    /// People my pending request went to, newest request first.
    public var outgoing: [IdentityHash]

    public init(me: IdentityHash) {
        self.me = me
        statuses = [:]
        friends = []
        incoming = []
        outgoing = []
    }

    public func status(of other: IdentityHash) -> Status {
        statuses[other] ?? .none
    }

    public static func rebuild(me: IdentityHash, from records: [RecordEnvelope]) -> FriendBook {
        var byOther: [IdentityHash: [Event]] = [:]
        for envelope in records {
            guard let parties = envelope.scope.parties else { continue }
            let other: IdentityHash
            if parties.low == me {
                other = parties.high
            } else if parties.high == me {
                other = parties.low
            } else {
                continue
            }
            guard let event = Event(envelope, parties: (me, other)) else { continue }
            byOther[other, default: []].append(event)
        }

        var book = FriendBook(me: me)
        var incoming: [(IdentityHash, UInt64)] = []
        var outgoing: [(IdentityHash, UInt64)] = []
        for (other, events) in byOther {
            var pair = PairState()
            for event in events.sorted(by: Event.precedes) {
                pair.apply(event)
            }
            if pair.friends {
                book.friends.insert(other)
                book.statuses[other] = .friends
            } else if let at = pair.requestedAt[me] {
                book.statuses[other] = .requestedByMe
                outgoing.append((other, at))
            } else if let at = pair.requestedAt[other] {
                book.statuses[other] = .requestedByThem
                incoming.append((other, at))
            }
        }
        book.incoming = newestFirst(incoming)
        book.outgoing = newestFirst(outgoing)
        return book
    }

    private static func newestFirst(_ list: [(IdentityHash, UInt64)]) -> [IdentityHash] {
        list.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }.map(\.0)
    }

    private struct Event {
        enum Action { case request, accept, unfriend }
        var action: Action
        var author: IdentityHash
        var issuedAt: UInt64
        var id: RecordID

        /// nil unless the record is a well-formed friendship record between exactly these parties.
        init?(_ envelope: RecordEnvelope, parties: (IdentityHash, IdentityHash)) {
            let (a, b) = parties
            guard a != b, envelope.scope == .direct(a, b) else { return nil }
            let author = envelope.author
            guard author == a || author == b else { return nil }
            let target = author == a ? b : a
            let to: IdentityHash
            switch envelope.kind {
            case .friendRequest:
                guard let record = envelope.decode(FriendRequestBody.self) else { return nil }
                to = record.body.to
                action = .request
            case .friendAccept:
                guard let record = envelope.decode(FriendAcceptBody.self) else { return nil }
                to = record.body.to
                action = .accept
            case .unfriend:
                guard let record = envelope.decode(UnfriendBody.self) else { return nil }
                to = record.body.to
                action = .unfriend
            default:
                return nil
            }
            guard to == target else { return nil }
            self.author = author
            issuedAt = envelope.issuedAt
            id = envelope.id
        }

        static func precedes(_ x: Event, _ y: Event) -> Bool {
            x.issuedAt != y.issuedAt ? x.issuedAt < y.issuedAt : x.id < y.id
        }
    }

    private struct PairState {
        /// Who has a request standing since the last reset, and when they sent it.
        var requestedAt: [IdentityHash: UInt64] = [:]
        var friends = false

        mutating func apply(_ event: Event) {
            switch event.action {
            case .unfriend:
                requestedAt = [:]
                friends = false
            case .request:
                guard !friends else { return }
                if requestedAt.keys.contains(where: { $0 != event.author }) {
                    friends = true
                    requestedAt = [:]
                } else if requestedAt[event.author] == nil {
                    requestedAt[event.author] = event.issuedAt
                }
            case .accept:
                guard !friends else { return }
                // The accept's target is the other party; only their standing request counts.
                if requestedAt.keys.contains(where: { $0 != event.author }) {
                    friends = true
                    requestedAt = [:]
                }
            }
        }
    }
}

/// Every person's Friends circle.
public enum FriendsCircle {
    public static let name = "Friends"

    /// The first 16 bytes of `SHA256("friends" ‖ owner)`.
    public static func id(of owner: IdentityHash) -> CircleID {
        var data = Data("friends".utf8)
        data.append(owner.bytes)
        return CircleID(unchecked: Data(SHA256.hash(data: data).prefix(CircleID.length)))
    }
}

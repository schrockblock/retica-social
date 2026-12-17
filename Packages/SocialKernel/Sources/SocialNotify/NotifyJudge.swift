import Foundation
import CryptoKit
import ReTiCAPushCore

/// What the extension does with one decoded packet.
public enum NotifyDecision: Equatable, Sendable {
    case banner(title: String, body: String)
    case silent
}

/// The receiver-side judge: the ONLY thing that turns a pushed packet into a banner. Pure.
///
/// Reads the record fields (kind, scope, author, body) itself, from the inline record's JSON or
/// the nudge's fields, because SocialNotify cannot import SocialKernel. The shapes it reads mirror
/// SocialKernel's `SignedRecord`, `Scope.wire`, `RecordKind`, `PostBody`, `CommentBody`,
/// `FriendRequestBody`, `FriendAcceptBody` and `FriendsCircle.id(of:)`.
///
/// Banners:
/// - post in the sender's Friends circle or the sender's public log, from a friend: "<Name> posted";
/// - post in a group circle both of us are members of: "<Name> posted in <Circle>";
/// - post in a personal circle I am in, from a friend or a co-member: "<Name> posted";
/// - post in a circle the snapshot does not list (pending, left or unknown), from anyone: silent;
/// - comment on one of my posts, from a friend or a co-member: "<Name> commented on your post";
/// - friend request to me from anyone not blocked: "<Name> sent you a friend request";
/// - friend accept to me from anyone not blocked: "<Name> accepted your friend request";
/// - public (`open`) group at or below the large limit: as a group above;
/// - large public group (listed only when I take part; no members listed): a friend's post,
///   "<Name> posted in <Circle>"; anyone's comment on my post, "<Name> commented on your post", or
///   on a post in `threads`, "<Name> also commented in <Circle>"; nobody else's post;
/// - invite to me (direct scope) from anyone not blocked: "<Name> invited you to <Group>", the
///   group named by the body's `GroupPointer` (silent when its id does not match owner and
///   nonce), or "<Name> invited you to a group" for a nudge;
/// - a post with a valid event (`NotifyEvent`), inline: as a post above, with "posted an event"
///   for "posted", and the body "<title>, <day and time>"; an invalid event is left out, and a
///   post with nothing else (blank text, no photos) is silent, as the fold drops it; a post whose
///   `event` SocialKernel cannot read at all (`NotifyEvent.isReadable`) is silent, as the fold
///   drops it whole;
/// - an event change, inline, from the host of an event the snapshot lists in `going`:
///   "<Name> changed <new title>", body "<day and time>[, <place>]", or "<Name> cancelled
///   <title>", body "<day and time>". A nudge, an `rsvp`, anyone else's change, and a change
///   SocialKernel cannot read (an unknown key, an unreadable event): silent.
/// The body is the post or comment text (inline only, cut to `bodyLimit`), else empty.
/// A post, comment or invitation whose text or group name has a hidden word is silent (a nudge
/// carries no text to look in), as is an event whose title or place has one.
/// Everything else is silent. No snapshot: "New activity" with no content, for anything that decoded.
public enum NotifyJudge {
    public static let bodyLimit = 140
    public static let fallback = NotifyDecision.banner(title: "New activity", body: "")

    /// `timeZone` and `locale` say how an event's day and time read (the phone's own by default).
    public static func decide(_ packet: SyncPacket, snapshot: NotifySnapshot?,
                              timeZone: TimeZone = .current, locale: Locale = .current) -> NotifyDecision {
        guard let snapshot else { return fallback }
        guard let item = PacketItem(packet) else { return .silent }
        let me = snapshot.me
        let sender = item.sender
        guard sender != me, !snapshot.blocked.contains(sender) else { return .silent }
        let isFriend = snapshot.friends.contains(sender)
        let hidden = HiddenWords(snapshot.hiddenWords ?? [])
        let name = snapshot.names[sender.pushHex] ?? String(sender.pushHex.prefix(8))

        /// The circle the record is in, if the snapshot holds it.
        var circle: NotifySnapshot.CircleInfo? {
            guard case let .circle(id) = item.scope else { return nil }
            return snapshot.circles[id.pushHex]
        }
        /// Friend, or a fellow member of the circle the record is in. In a large public group, which
        /// lists no members, anyone not blocked (the snapshot lists it only when I take part).
        var allowed: Bool {
            guard !isFriend else { return true }
            guard let circle else { return false }
            if isLargeOpen(circle) { return true }
            return circle.members.contains(me) && circle.members.contains(sender)
        }

        switch item.kind {
        case "post":
            let body: String
            // "posted an event" for a post with a valid event. An invalid event is left out, as
            // SocialKernel's fold leaves it out, and the post judges as an ordinary one. A nudge
            // carries no body, so it cannot tell: "posted".
            var posted = "posted"
            if let fields = item.body {
                guard let text = fields["text"]?.string, !hidden.match(text) else { return .silent }
                // An `event` SocialKernel cannot read (a `null`, an unknown key, a wrong type)
                // makes the whole post unreadable there: the fold drops it.
                if let event = fields["event"], !NotifyEvent.isReadable(event) { return .silent }
                if let event = NotifyEvent(fields["event"]) {
                    guard !hides(hidden, event.title, event.place) else { return .silent }
                    posted = "posted an event"
                    body = excerpt("\(event.title), \(when(event.start, timeZone: timeZone, locale: locale))")
                } else {
                    // SocialKernel's fold drops a post with an invalid event and nothing else to
                    // show: no text and no photos. (Photos are not checked here, as before events.)
                    if fields["event"] != nil, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !hasMedia(fields) {
                        return .silent
                    }
                    body = excerpt(text)
                }
            } else {
                body = ""
            }
            switch item.scope {
            case let .publicLog(owner):
                guard owner == sender, isFriend else { return .silent }
                return .banner(title: "\(name) \(posted)", body: body)
            case let .circle(id):
                if id == friendsCircleID(of: sender) {
                    guard isFriend else { return .silent }
                    return .banner(title: "\(name) \(posted)", body: body)
                }
                // The snapshot lists every circle I have accepted. One it does not list is a
                // group I have not accepted yet, have left, or never knew: no banner.
                guard let circle else { return .silent }
                if isLargeOpen(circle) {
                    // A large public group: only my friends' posts. The snapshot lists it only
                    // when I take part, and lists no members.
                    guard isFriend else { return .silent }
                    return .banner(title: "\(name) \(posted) in \(circle.name)", body: body)
                }
                guard circle.members.contains(me) else { return .silent }
                switch circle.kind {
                case .group, .open:
                    // A public group at or below the large limit judges as a private group.
                    guard circle.members.contains(sender) else { return .silent }
                    return .banner(title: "\(name) \(posted) in \(circle.name)", body: body)
                case .personal:
                    guard allowed else { return .silent }
                    return .banner(title: "\(name) \(posted)", body: body)
                case .friends:
                    // Someone else's Friends circle: only its owner posts there.
                    return .silent
                }
            case .direct:
                return .silent
            }

        case "comment":
            let body: String
            var onMyPost = isOnlyMine(item.scope, me: me)
            var onMyThread = false
            if let fields = item.body {
                guard let postHex = fields["post"]?.string, let post = Data(pushHex: postHex),
                      post.count == 32, postHex == post.pushHex,
                      let text = fields["text"]?.string, !hidden.match(text)
                else { return .silent }
                onMyPost = onMyPost || snapshot.myPosts.contains(post)
                // A post I commented on counts in a large public group only.
                if let circle, isLargeOpen(circle) {
                    onMyThread = snapshot.threads.contains(post)
                }
                body = excerpt(text)
            } else {
                body = ""
            }
            guard allowed else { return .silent }
            if onMyPost { return .banner(title: "\(name) commented on your post", body: body) }
            if onMyThread, let circle {
                return .banner(title: "\(name) also commented in \(circle.name)", body: body)
            }
            return .silent

        case "invite":
            // A public-group invitation in the two-person scope of sender and me. The body is a
            // `GroupPointer`; a nudge carries none, so it names no group.
            guard case let .direct(low, high) = item.scope,
                  Set([low, high]) == Set([sender, me])
            else { return .silent }
            guard let fields = item.body else {
                return .banner(title: "\(name) invited you to a group", body: "")
            }
            guard let group = groupName(fields), !hidden.match(group) else { return .silent }
            return .banner(title: "\(name) invited you to \(group)", body: "")

        case "friendRequest", "friendAccept":
            guard case let .direct(low, high) = item.scope,
                  Set([low, high]) == Set([sender, me])
            else { return .silent }
            if let fields = item.body {
                guard fields["to"]?.string == me.pushHex else { return .silent }
            }
            return item.kind == "friendRequest"
                ? .banner(title: "\(name) sent you a friend request", body: "")
                : .banner(title: "\(name) accepted your friend request", body: "")

        case "eventEdit":
            // Only to people going, only from the host, inline only: a nudge names no post (and
            // has no body to show), so it is silent. The details must be valid, as the fold
            // ignores an invalid edit, and readable as SocialKernel reads it: no key it does not
            // know, here or in the event (`NotifyEvent`), or it drops the edit.
            guard let fields = item.body, Set(fields.keys).isSubset(of: ["post", "event", "cancelled"]),
                  let postHex = fields["post"]?.string, let post = Data(pushHex: postHex),
                  post.count == 32, postHex == post.pushHex,
                  let going = snapshot.going?[postHex], going.host == sender,
                  let event = NotifyEvent(fields["event"]),
                  case let .bool(cancelled)? = fields["cancelled"]
            else { return .silent }
            guard !hidden.match(going.title), !hides(hidden, event.title, event.place) else { return .silent }
            let day = when(event.start, timeZone: timeZone, locale: locale)
            if cancelled {
                return .banner(title: "\(name) cancelled \(going.title)", body: day)
            }
            return .banner(title: "\(name) changed \(event.title)",
                           body: excerpt(event.place.map { "\(day), \($0)" } ?? day))

        default:
            // reaction, rsvp (the host sees the count; no banner per guest), roster, retract,
            // leave, unfriend, profile, join, ban, groupCard, and any kind added later.
            return .silent
        }
    }

    /// Whether a post body names any photos (a non-empty `media`; valid or not is not checked).
    static func hasMedia(_ fields: [String: PacketJSONValue]) -> Bool {
        guard case let .array(items)? = fields["media"] else { return false }
        return !items.isEmpty
    }

    /// Whether an event's title or place has a hidden word.
    static func hides(_ hidden: HiddenWords, _ title: String, _ place: String?) -> Bool {
        hidden.match(title) || place.map(hidden.match) == true
    }

    /// An event's start as a banner shows it: weekday, day, month and time in `timeZone`, in
    /// `locale`'s order and clock ("Sat 19 Dec at 17:00" in en_GB, "Sat, Dec 19 at 5:00 PM" in en_US).
    public static func when(_ start: UInt64, timeZone: TimeZone, locale: Locale) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate("EEEdMMMjmm")
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(start)))
    }

    /// An `open` circle the snapshot marks large (its members are not listed).
    static func isLargeOpen(_ circle: NotifySnapshot.CircleInfo) -> Bool {
        circle.kind == .open && circle.large
    }

    /// The group name in a `GroupPointer` body (`circle`, `owner`, `nonce`, `name`), cut to
    /// `nameLimit`, when the circle id is the one owner and nonce derive (SocialKernel's
    /// `CircleID.derived`) and the name is not blank; else nil.
    static func groupName(_ fields: [String: PacketJSONValue]) -> String? {
        func hash(_ key: String) -> Data? {
            guard let hex = fields[key]?.string, let data = Data(pushHex: hex), data.count == 16,
                  data.pushHex == hex
            else { return nil }
            return data
        }
        guard let circle = hash("circle"), let owner = hash("owner"), let nonce = hash("nonce"),
              circle == derivedCircleID(owner: owner, nonce: nonce),
              let name = fields["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty
        else { return nil }
        return name.count > nameLimit ? String(name.prefix(nameLimit - 1)) + "…" : name
    }

    /// The longest group name a banner title shows.
    public static let nameLimit = 60

    /// SocialKernel's `CircleID.derived(owner:nonce:)`: the first 16 bytes of
    /// `SHA256("circle" ‖ owner ‖ nonce)`.
    static func derivedCircleID(owner: Data, nonce: Data) -> Data {
        var data = Data("circle".utf8)
        data.append(owner)
        data.append(nonce)
        return Data(SHA256.hash(data: data).prefix(16))
    }

    /// `text` cut to `bodyLimit` characters, the last of them an ellipsis, when longer.
    public static func excerpt(_ text: String) -> String {
        guard text.count > bodyLimit else { return text }
        return String(text.prefix(bodyLimit - 1)) + "…"
    }

    /// SocialKernel's `FriendsCircle.id(of:)`: the first 16 bytes of `SHA256("friends" ‖ owner)`.
    static func friendsCircleID(of owner: Data) -> Data {
        var data = Data("friends".utf8)
        data.append(owner)
        return Data(SHA256.hash(data: data).prefix(16))
    }

    /// Scopes only I write posts to, so any comment in them is on my post.
    static func isOnlyMine(_ scope: WireScope, me: Data) -> Bool {
        switch scope {
        case let .publicLog(owner): return owner == me
        case let .circle(id): return id == friendsCircleID(of: me)
        case .direct: return false
        }
    }
}

/// SocialKernel's `Scope`, parsed from its wire form: `p:<hex>`, `c:<hex>`, `d:<low>:<high>`, all
/// lowercase 32-hex-digit (16-byte) values, the `direct` parties in ascending order.
enum WireScope: Equatable {
    case publicLog(Data)
    case circle(Data)
    case direct(Data, Data)

    init?(wire: String) {
        let parts = wire.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        func hash(_ hex: String) -> Data? {
            guard let data = Data(pushHex: hex), data.count == 16, data.pushHex == hex else { return nil }
            return data
        }
        switch parts.first {
        case "p":
            guard parts.count == 2, let owner = hash(parts[1]) else { return nil }
            self = .publicLog(owner)
        case "c":
            guard parts.count == 2, let id = hash(parts[1]) else { return nil }
            self = .circle(id)
        case "d":
            guard parts.count == 3, let low = hash(parts[1]), let high = hash(parts[2]),
                  parts[1] < parts[2]
            else { return nil }
            self = .direct(low, high)
        default:
            return nil
        }
    }
}

/// The fields the judge reads from either packet form. `body` is nil for a nudge.
struct PacketItem {
    var sender: Data
    var kind: String
    var scope: WireScope
    var body: [String: PacketJSONValue]?

    /// The inline record's JSON fields, as `SignedRecord` encodes them.
    private struct RecordFields: Decodable {
        var author: String
        var scope: String
        var kind: String
        var body: PacketJSONValue
    }

    init?(_ packet: SyncPacket) {
        switch packet {
        case let .inline(recordJSON):
            guard let record = try? JSONDecoder().decode(RecordFields.self, from: recordJSON),
                  let author = Data(pushHex: record.author), author.count == 16,
                  let scope = WireScope(wire: record.scope),
                  case let .object(fields) = record.body
            else { return nil }
            sender = author
            kind = record.kind
            self.scope = scope
            body = fields
        case let .nudge(scopeWire, _, sender, kind):
            guard sender.count == 16, let scope = WireScope(wire: scopeWire) else { return nil }
            self.sender = sender
            self.kind = kind
            self.scope = scope
            body = nil
        }
    }
}

extension PacketJSONValue {
    var string: String? {
        guard case let .string(value) = self else { return nil }
        return value
    }
}

import Foundation

/// The one rule that must hold: a record is served only to a reader allowed by `mayRead`, and
/// accepted only if `mayWrite` holds. Both are pure over the circles I hold.
public enum Authorization {
    /// Answers to a post (an `rsvp` too): what a member who is not the owner may write in a `friends` or `personal`
    /// circle, and anyone in someone else's public log.
    /// Not `eventEdit`: only the post's owner changes an event.
    public static let memberAnswerKinds: Set<RecordKind> = [.comment, .reaction, .retract, .rsvp]

    /// Whether `reader` may be served records in `scope`.
    ///
    /// - `publicLog`: anyone, including an unidentified (`nil`) reader.
    /// - `circle`: an identified reader listed in the newest roster I hold for it (owner included).
    ///   An `open` circle (a public group): anyone, including `nil`.
    ///   An unknown or dissolved circle is readable by no one.
    /// - `direct`: one of its two parties.
    public static func mayRead(_ scope: Scope, reader: IdentityHash?, book: CircleBook) -> Bool {
        switch scope {
        case .publicLog:
            return true
        case let .circle(id):
            guard let circle = book.circles[id], !circle.dissolved else { return false }
            if circle.kind == .open { return true }
            guard let reader else { return false }
            return circle.members.contains(reader)
        case .direct:
            guard let reader, let parties = scope.parties else { return false }
            return reader == parties.low || reader == parties.high
        }
    }

    /// The one exception to `mayRead`: someone the newest roster of a circle dropped (removed, left,
    /// or the circle dissolved) may be served that roster and nothing else of the circle. It was
    /// addressed to them anyway (`Recipients.of` sends a roster to the members it removes); this
    /// lets it reach them when it is too large for one packet and arrives as a nudge they pull.
    ///
    /// `formerMembers`: everyone listed by any roster of the circle the server holds from its owner.
    public static func mayReadRemoval(_ roster: RecordEnvelope, reader: IdentityHash?, book: CircleBook,
                                      formerMembers: Set<IdentityHash>) -> Bool {
        guard let reader, roster.kind == .roster, case let .circle(id) = roster.scope,
              let circle = book.circles[id], roster.author == circle.owner,
              let body = roster.decode(RosterBody.self)?.body, body.circle == id,
              body.revision == circle.revision
        else { return false }
        return !circle.members.contains(reader) && formerMembers.contains(reader)
    }

    /// Whether `record`'s author may write to its scope. The envelope was verified when it was made.
    ///
    /// - `publicLog(a)`: `a` writes any kind that belongs there, a `groupCard` only with a valid
    ///   `GroupPointer` body. Anyone else writes only answers (`memberAnswerKinds`): a Public post's
    ///   audience is anyone. As below, whether a retract removes anything is the fold's rule.
    /// - `direct(a, b)`: `a` or `b`. An `invite` only with a valid `GroupPointer` body.
    /// - `groupCard` anywhere but a public log, `invite` anywhere but a direct scope, and `join`
    ///   or `ban` anywhere but an `open` circle: refused.
    /// - `circle` of kind `open`: see `mayWriteOpen`.
    /// - `circle`, kind `roster`: only a body that decodes as `RosterBody`, names this circle, and
    ///   whose id belongs to its author (`RosterBody.idBelongs(to:)`), so a forged roster is not
    ///   stored even for a circle I have not seen yet. For a known circle the author must also be
    ///   its owner and it must not be dissolved (the roster fold then requires a higher revision).
    /// - `circle`, kind `leave`: a current member.
    /// - `circle` of kind `friends` or `personal`: the owner writes any kind; any other current
    ///   member writes only `comment`, `reaction`, `rsvp` and `retract` (so a friend can answer my Friends
    ///   post); `post`, `eventEdit` and `roster` stay owner-only. Whether a retract may remove its target (only
    ///   its own author's records, in the same scope) is the feed fold's rule (`FeedFold`), not
    ///   this one.
    /// - `circle` of kind `group`, any other kind: any current member. An `eventEdit` by a member
    ///   who did not write the post is stored but ignored by the feed fold.
    ///   Unknown or dissolved circle: refused (the caller may hold the record until a roster arrives).
    public static func mayWrite(_ record: RecordEnvelope, book: CircleBook) -> Bool {
        if circleOnlyKinds.contains(record.kind) {
            guard case .circle = record.scope else { return false }
        }
        switch record.scope {
        case let .publicLog(owner):
            guard record.author == owner else { return memberAnswerKinds.contains(record.kind) }
            switch record.kind {
            case .groupCard: return hasValidPointer(record)
            case .invite: return false
            default: return true
            }
        case .direct:
            guard let parties = record.scope.parties,
                  record.author == parties.low || record.author == parties.high
            else { return false }
            switch record.kind {
            case .invite: return hasValidPointer(record)
            case .groupCard: return false
            default: return true
            }
        case let .circle(id):
            if record.kind == .groupCard || record.kind == .invite { return false }
            if record.kind == .roster {
                guard let roster = record.decode(RosterBody.self),
                      roster.body.circle == id,
                      roster.body.idBelongs(to: record.author)
                else { return false }
                guard let circle = book.circles[id] else { return true }
                return record.author == circle.owner && !circle.dissolved
            }
            guard let circle = book.circles[id] else { return false }
            guard !circle.dissolved else { return false }
            if circle.kind == .open { return mayWriteOpen(record, circle: circle, book: book) }
            if circleOnlyKinds.contains(record.kind) { return false }
            if record.kind == .leave { return circle.members.contains(record.author) }
            switch circle.kind {
            case .friends, .personal:
                if record.author == circle.owner { return true }
                return circle.members.contains(record.author) && memberAnswerKinds.contains(record.kind)
            case .group:
                return circle.members.contains(record.author)
            case .open:
                return false   // handled above
            }
        }
    }

    /// Kinds that only mean something in an `open` circle.
    static let circleOnlyKinds: Set<RecordKind> = [.join, .ban]

    /// `mayWrite` in a known, undissolved `open` circle (`roster` is checked before this):
    /// - `join`: the body names this circle and the author is not banned;
    /// - `leave`: the author is a participant;
    /// - `ban`: the author is a moderator (`Circle.members`), the body names this circle, and its
    ///   target is not the owner;
    /// - any other kind: the author is a participant.
    private static func mayWriteOpen(_ record: RecordEnvelope, circle: Circle, book: CircleBook) -> Bool {
        switch record.kind {
        case .join:
            guard let body = record.decode(JoinBody.self)?.body, body.circle == circle.id else { return false }
            return !book.isBanned(record.author, in: circle.id)
        case .ban:
            guard circle.members.contains(record.author),
                  let body = record.decode(BanBody.self)?.body, body.circle == circle.id
            else { return false }
            return body.member != circle.owner
        default:
            return book.isParticipant(record.author, in: circle.id)
        }
    }

    /// Whether a `groupCard` or `invite` record's body decodes as a valid `GroupPointer`.
    private static func hasValidPointer(_ record: RecordEnvelope) -> Bool {
        record.decode(GroupPointer.self)?.body.isValid ?? false
    }
}

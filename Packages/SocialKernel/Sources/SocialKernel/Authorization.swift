import Foundation

/// The one rule that must hold: a record is served only to a reader allowed by `mayRead`, and
/// accepted only if `mayWrite` holds. Both are pure over the circles I hold.
public enum Authorization {
    /// Whether `reader` may be served records in `scope`.
    ///
    /// - `publicLog`: anyone, including an unidentified (`nil`) reader.
    /// - `circle`: an identified reader listed in the newest roster I hold for it (owner included).
    ///   An unknown or dissolved circle is readable by no one.
    /// - `direct`: one of its two parties.
    public static func mayRead(_ scope: Scope, reader: IdentityHash?, book: CircleBook) -> Bool {
        switch scope {
        case .publicLog:
            return true
        case let .circle(id):
            guard let reader, let circle = book.circles[id], !circle.dissolved else { return false }
            return circle.members.contains(reader)
        case .direct:
            guard let reader, let parties = scope.parties else { return false }
            return reader == parties.low || reader == parties.high
        }
    }

    /// Whether `record`'s author may write to its scope. The envelope was verified when it was made.
    ///
    /// - `publicLog(a)`: only `a`.
    /// - `direct(a, b)`: `a` or `b`.
    /// - `circle`, kind `roster`: only a body that decodes as `RosterBody`, names this circle, and
    ///   whose id belongs to its author (`RosterBody.idBelongs(to:)`), so a forged roster is not
    ///   stored even for a circle I have not seen yet. For a known circle the author must also be
    ///   its owner and it must not be dissolved (the roster fold then requires a higher revision).
    /// - `circle`, kind `leave`: a current member.
    /// - `circle`, any other kind: the owner for `friends` and `personal`; any member for `group`.
    ///   Unknown or dissolved circle: refused (the caller may hold the record until a roster arrives).
    public static func mayWrite(_ record: RecordEnvelope, book: CircleBook) -> Bool {
        switch record.scope {
        case let .publicLog(owner):
            return record.author == owner
        case .direct:
            guard let parties = record.scope.parties else { return false }
            return record.author == parties.low || record.author == parties.high
        case let .circle(id):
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
            if record.kind == .leave { return circle.members.contains(record.author) }
            switch circle.kind {
            case .friends, .personal:
                return record.author == circle.owner
            case .group:
                return circle.members.contains(record.author)
            }
        }
    }
}

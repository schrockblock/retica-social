import Foundation

/// What a record is. Its raw value is part of the signed preamble: FROZEN once shipped.
public enum RecordKind: String, Codable, Sendable, CaseIterable {
    case profile
    case post
    case comment
    case reaction
    case retract
    case friendRequest
    case friendAccept
    case unfriend
    case roster
    case leave
    /// A person joins an `open` circle (`JoinBody`), signed by the joiner, in the circle's scope.
    case join
    /// A moderator removes (or, with `lifted`, restores) a person in an `open` circle (`BanBody`).
    case ban
    /// "I am in this public group", in my public log (`GroupPointer`).
    case groupCard
    /// "Join this public group", in the two-person scope with the invitee (`GroupPointer`).
    case invite
    /// "I'm going", "Can't go", or taking that back, in the event post's scope (`RSVPBody`).
    case rsvp
    /// The host changes or cancels their event, in the post's scope (`EventEditBody`).
    case eventEdit
}

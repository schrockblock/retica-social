import Foundation

/// The event part of a `post` or `eventEdit` body, read from its JSON fields (SocialNotify cannot
/// import SocialKernel, so this mirrors `EventDetails`: `title`, `start`, `end?`, `place?`, times
/// in Unix seconds).
///
/// Only a valid event is made. The rules MUST match SocialKernel's `EventDetails.isValid` (checked
/// against it by `SocialFeaturesTests/NotifySnapshotTests`): title 1 to 80 characters and place,
/// when present, 1 to 120 (Swift `Character`s), both already trimmed of whitespace and newlines,
/// neither with a control character (general category Cc only), and `end`, when present, after
/// `start`. A missing or `null` `end` or `place` is absent, as `decodeIfPresent` reads it; a field
/// of the wrong type makes no event.
struct NotifyEvent: Equatable, Sendable {
    var title: String
    var start: UInt64
    var end: UInt64?
    var place: String?

    static let titleLimit = 1...80
    static let placeLimit = 1...120

    /// The event in `value` (a JSON object), or nil when it is missing, malformed or invalid.
    init?(_ value: PacketJSONValue?) {
        guard case let .object(fields)? = value,
              let title = fields["title"]?.string,
              let start = fields["start"]?.unsigned
        else { return nil }
        var end: UInt64?
        switch fields["end"] {
        case nil, .null?: end = nil
        case let field?:
            guard let value = field.unsigned else { return nil }
            end = value
        }
        var place: String?
        switch fields["place"] {
        case nil, .null?: place = nil
        case let field?:
            guard let value = field.string else { return nil }
            place = value
        }
        guard Self.isValid(title: title, start: start, end: end, place: place) else { return nil }
        self.title = title
        self.start = start
        self.end = end
        self.place = place
    }

    /// The validity rule, on plain values (also what the agreement test drives).
    static func isValid(title: String, start: UInt64, end: UInt64?, place: String?) -> Bool {
        guard isTrimmed(title), titleLimit.contains(title.count), !hasControl(title) else { return false }
        if let place {
            guard isTrimmed(place), placeLimit.contains(place.count), !hasControl(place) else { return false }
        }
        if let end, end <= start { return false }
        return true
    }

    private static func isTrimmed(_ s: String) -> Bool {
        s.trimmingCharacters(in: .whitespacesAndNewlines) == s
    }

    /// Only general category Cc counts as control (never Cf, so ZWJ and ZWNJ pass).
    private static func hasControl(_ s: String) -> Bool {
        s.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }
}

extension PacketJSONValue {
    /// A non-negative whole number, as a JSON number decodes to `UInt64`.
    var unsigned: UInt64? {
        switch self {
        case let .uint(value): return value
        case let .int(value) where value >= 0: return UInt64(value)
        default: return nil
        }
    }
}

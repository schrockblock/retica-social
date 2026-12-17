import Foundation

/// The event part of a `post` or `eventEdit` body, read from its JSON fields (SocialNotify cannot
/// import SocialKernel, so this mirrors `EventDetails`: `title`, `start`, `end?`, `place?`, times
/// in Unix seconds).
///
/// Only a valid event is made. The rules MUST match SocialKernel's `EventDetails.isValid` (checked
/// against it by `SocialFeaturesTests/NotifySnapshotTests`): title 1 to 80 characters and place,
/// when present, 1 to 120 (Swift `Character`s), both already trimmed of whitespace and newlines,
/// neither with a control character (general category Cc only), `start` and `end` at most
/// `latestTime` (the end of the year 9999 UTC), and `end`, when present, after `start` and at most
/// `longestDuration` (31 days) after it.
///
/// It is read as strictly as SocialKernel reads a signed record (`RecordEnvelope.decode`), which
/// re-encodes the typed body and checks the signature over it: a key it does not know, an explicit
/// `null` (a nil `end` or `place` is left out, never `null`) or a field of the wrong type changes
/// the bytes or fails to decode, and the fold drops the whole post or edit (`isReadable`).
struct NotifyEvent: Equatable, Sendable {
    var title: String
    var start: UInt64
    var end: UInt64?
    var place: String?

    static let titleLimit = 1...80
    static let placeLimit = 1...120
    static let latestTime: UInt64 = 253_402_300_799
    static let longestDuration: UInt64 = 31 * 86_400
    static let keys: Set<String> = ["title", "start", "end", "place"]

    /// The event in `value` (a JSON object), or nil when it is missing, unreadable or invalid.
    init?(_ value: PacketJSONValue?) {
        guard let value, Self.isReadable(value), case let .object(fields) = value,
              let title = fields["title"]?.string,
              let start = fields["start"]?.unsigned
        else { return nil }
        let end = fields["end"]?.unsigned
        let place = fields["place"]?.string
        guard Self.isValid(title: title, start: start, end: end, place: place) else { return nil }
        self.title = title
        self.start = start
        self.end = end
        self.place = place
    }

    /// Whether SocialKernel reads `value` as `EventDetails` inside a signed record at all (valid
    /// or not): an object with only the known keys, a string `title`, a whole non-negative `start`,
    /// and, when present, a whole non-negative `end` and a string `place`, none of them `null`.
    static func isReadable(_ value: PacketJSONValue) -> Bool {
        guard case let .object(fields) = value, Set(fields.keys).isSubset(of: keys),
              fields["title"]?.string != nil, fields["start"]?.unsigned != nil
        else { return false }
        if let end = fields["end"], end.unsigned == nil { return false }
        if let place = fields["place"], place.string == nil { return false }
        return true
    }

    /// The validity rule, on plain values (also what the agreement test drives).
    static func isValid(title: String, start: UInt64, end: UInt64?, place: String?) -> Bool {
        guard isTrimmed(title), titleLimit.contains(title.count), !hasControl(title) else { return false }
        if let place {
            guard isTrimmed(place), placeLimit.contains(place.count), !hasControl(place) else { return false }
        }
        guard start <= latestTime else { return false }
        if let end {
            guard end > start, end <= latestTime, end - start <= longestDuration else { return false }
        }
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

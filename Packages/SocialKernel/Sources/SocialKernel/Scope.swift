import Foundation

/// The audience a record is addressed to.
///
/// `direct(a, b)` is unordered: `direct(a, b) == direct(b, a)`, both hash alike and both have the
/// same `wire`. A pattern match sees the parties in the order they were written; use `parties`
/// for the sorted pair.
public enum Scope: Hashable, Codable, Sendable, CustomStringConvertible {
    /// The author's public log. Anyone may read it.
    case publicLog(IdentityHash)
    /// A circle (friends, group, personal), governed by its roster.
    case circle(CircleID)
    /// The two-person log between these parties (friend requests).
    case direct(IdentityHash, IdentityHash)

    /// `p:<hex>`, `c:<hex>` or `d:<hexLow>:<hexHigh>`. Part of every record's signed preamble.
    public var wire: String {
        switch self {
        case let .publicLog(author):
            return "p:\(author.hex)"
        case let .circle(id):
            return "c:\(id.hex)"
        case let .direct(a, b):
            let (low, high) = a < b ? (a, b) : (b, a)
            return "d:\(low.hex):\(high.hex)"
        }
    }

    /// The sorted pair of a `direct` scope; nil for other scopes.
    public var parties: (low: IdentityHash, high: IdentityHash)? {
        guard case let .direct(a, b) = self else { return nil }
        return a < b ? (a, b) : (b, a)
    }

    /// Parses `wire`. A `direct` wire must list its parties in ascending order, so every scope has
    /// exactly one wire form.
    public init?(wire: String) {
        let parts = wire.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        switch parts.first {
        case "p":
            guard parts.count == 2, let author = IdentityHash(hex: parts[1]), parts[1] == author.hex else { return nil }
            self = .publicLog(author)
        case "c":
            guard parts.count == 2, let id = CircleID(hex: parts[1]), parts[1] == id.hex else { return nil }
            self = .circle(id)
        case "d":
            guard parts.count == 3,
                  let low = IdentityHash(hex: parts[1]), parts[1] == low.hex,
                  let high = IdentityHash(hex: parts[2]), parts[2] == high.hex,
                  low < high
            else { return nil }
            self = .direct(low, high)
        default:
            return nil
        }
    }

    public var description: String { wire }

    public static func == (lhs: Scope, rhs: Scope) -> Bool {
        lhs.wire == rhs.wire
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(wire)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let wire = try container.decode(String.self)
        guard let scope = Scope(wire: wire) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "invalid scope \(wire)")
        }
        self = scope
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wire)
    }
}

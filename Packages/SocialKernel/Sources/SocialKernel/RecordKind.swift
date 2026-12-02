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
}

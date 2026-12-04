import Foundation

/// One UTC day of a scope, summarised: the XOR of the first 8 bytes of every record id issued that
/// day. Two phones holding the same ids for a day have the same digest whatever order they got them.
public struct DayDigest: Codable, Equatable, Sendable {
    /// UTC days since 1970 (`ScopeDigest.day(of:)`).
    public var day: UInt32
    /// 8 bytes.
    public var xor: Data

    public init(day: UInt32, xor: Data) {
        self.day = day
        self.xor = xor
    }
}

/// One day's record ids, as a responder holds them (`SyncReply.differing`).
public struct DayIDs: Codable, Equatable, Sendable {
    public var day: UInt32
    public var ids: [RecordID]

    public init(day: UInt32, ids: [RecordID]) {
        self.day = day
        self.ids = ids
    }
}

/// What a digest needs of a stored record (`RecordStore.stamps`).
public struct RecordStamp: Equatable, Sendable {
    public var id: RecordID
    public var issuedAt: UInt64
    public var kind: RecordKind

    public init(id: RecordID, issuedAt: UInt64, kind: RecordKind) {
        self.id = id
        self.issuedAt = issuedAt
        self.kind = kind
    }
}

/// Day digests for reconciling a scope too big to list in a pull's `have` set. Pure.
public enum ScopeDigest {
    public static let millisecondsPerDay: UInt64 = 24 * 60 * 60 * 1000
    /// Bytes of each id folded into a digest, and the digest's length.
    public static let width = 8

    /// UTC days since 1970 of a timestamp in milliseconds since 1970.
    public static func day(of issuedAt: UInt64) -> UInt32 {
        UInt32(clamping: issuedAt / millisecondsPerDay)
    }

    /// One digest per day that holds at least one stamp, sorted by day.
    public static func days(_ stamps: [RecordStamp]) -> [DayDigest] {
        var byDay: [UInt32: UInt64] = [:]
        for stamp in stamps {
            byDay[day(of: stamp.issuedAt), default: 0] ^= prefix(stamp.id)
        }
        return byDay.keys.sorted().map { DayDigest(day: $0, xor: bytes(byDay[$0] ?? 0)) }
    }

    /// The XOR of the first 8 bytes of every id: 8 bytes, the same in any order (8 zero bytes for
    /// none). Covers a scope's `roster` and `ban` records of any age.
    public static func governance(_ ids: [RecordID]) -> Data {
        bytes(ids.reduce(UInt64(0)) { $0 ^ prefix($1) })
    }

    static func prefix(_ id: RecordID) -> UInt64 {
        id.bytes.prefix(width).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }

    static func bytes(_ value: UInt64) -> Data {
        Data((0..<width).map { UInt8(truncatingIfNeeded: value >> (8 * (width - 1 - $0))) })
    }
}

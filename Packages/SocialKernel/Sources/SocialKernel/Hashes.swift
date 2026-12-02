import Foundation

/// Lowercase hex of `bytes`.
func hexString(_ bytes: Data) -> String {
    let digits = Array("0123456789abcdef".utf8)
    var out = [UInt8]()
    out.reserveCapacity(bytes.count * 2)
    for byte in bytes {
        out.append(digits[Int(byte >> 4)])
        out.append(digits[Int(byte & 0x0F)])
    }
    return String(decoding: out, as: UTF8.self)
}

/// Non-delimited hex (either case) to bytes; nil on odd length or a non-hex character.
func parseHex(_ hex: String) -> Data? {
    let chars = Array(hex.utf8)
    guard chars.count % 2 == 0 else { return nil }
    var out = Data(capacity: chars.count / 2)
    var index = 0
    while index < chars.count {
        guard let high = nibble(chars[index]), let low = nibble(chars[index + 1]) else { return nil }
        out.append(high << 4 | low)
        index += 2
    }
    return out
}

private func nibble(_ c: UInt8) -> UInt8? {
    switch c {
    case UInt8(ascii: "0")...UInt8(ascii: "9"): return c - UInt8(ascii: "0")
    case UInt8(ascii: "a")...UInt8(ascii: "f"): return c - UInt8(ascii: "a") + 10
    case UInt8(ascii: "A")...UInt8(ascii: "F"): return c - UInt8(ascii: "A") + 10
    default: return nil
    }
}

/// A fixed-length byte string that encodes in JSON as lowercase hex.
public protocol FixedLengthHash: Hashable, Codable, Sendable, Comparable, CustomStringConvertible {
    static var length: Int { get }
    var bytes: Data { get }
    /// Traps unless `bytes.count == length`. Prefer the failable `init?(_:)` for untrusted input.
    init(unchecked bytes: Data)
}

extension FixedLengthHash {
    public var hex: String { hexString(bytes) }
    public var description: String { hex }

    /// nil unless `bytes` has exactly the type's length.
    public init?(_ bytes: Data) {
        guard bytes.count == Self.length else { return nil }
        self.init(unchecked: Data(bytes))
    }

    public init?(hex: String) {
        guard let data = parseHex(hex) else { return nil }
        self.init(data)
    }

    /// Bytewise lexicographic order (equal to the order of their lowercase hex).
    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.bytes.lexicographicallyPrecedes(rhs.bytes)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let hex = try container.decode(String.self)
        guard let value = Self(hex: hex) else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "expected \(Self.length * 2) hex digits")
        }
        self = value
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(hex)
    }
}

/// A Reticulum identity hash (`Identity.hash`, 16 bytes).
public struct IdentityHash: FixedLengthHash {
    public static let length = 16
    public let bytes: Data
    public init(unchecked bytes: Data) {
        precondition(bytes.count == Self.length, "IdentityHash needs \(Self.length) bytes")
        self.bytes = Data(bytes)
    }
}

/// A record's content address: SHA-256 of its signed preamble (32 bytes).
public struct RecordID: FixedLengthHash {
    public static let length = 32
    public let bytes: Data
    public init(unchecked bytes: Data) {
        precondition(bytes.count == Self.length, "RecordID needs \(Self.length) bytes")
        self.bytes = Data(bytes)
    }
}

/// A circle's id: 16 random bytes chosen by its creator.
public struct CircleID: FixedLengthHash {
    public static let length = 16
    public let bytes: Data
    public init(unchecked bytes: Data) {
        precondition(bytes.count == Self.length, "CircleID needs \(Self.length) bytes")
        self.bytes = Data(bytes)
    }

    public static func random() -> CircleID {
        var generator = SystemRandomNumberGenerator()
        return CircleID(unchecked: Data((0..<length).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
    }
}

import Foundation
import CryptoKit
import ReTiCA

/// One packet on a person's `reticasocial.sync` destination: either a whole signed record
/// (`inline`) or a signed "pull this from me" (`nudge`). Modelled on Nbhd's `SyncNudge` v2
/// (per-recipient signature, 383-byte cap), with an inline form added because a short post, a
/// friend request or a reaction fits in one packet and then needs no pull at all.
///
/// Wire (FROZEN once shipped):
///
/// - byte 0: version `0x01`; byte 1: type (`0` inline, `1` nudge).
/// - Inline: a msgpack array `[bin authorPublicKey(64), str scopeWire, str kind, uint issuedAt,
///   bin canonicalBody, bin signature(64)]`. The author hash and the record id are not sent: they
///   are the public key's identity hash and the SHA-256 of the preamble, so the receiver recomputes
///   them. No outer signature: the record is self-certifying, and `decode` rebuilds its JSON only if
///   it verifies.
/// - Nudge: `len(1) ‖ scopeWire ‖ recordID(32) ‖ sender(16) ‖ len(1) ‖ kind ‖ signature(64)`, the
///   Ed25519 signature covering every byte before it (version and type included) followed by the
///   recipient's 16-byte sync destination hash. The recipient hash is not on the wire; the verifier
///   supplies its own, so a nudge replayed to anyone else fails.
///
/// Lives in SocialNotify (no SocialKernel) so the notification service extension can decode it; the
/// preamble rule is therefore restated here and must match `SignedRecord.preamble`.
public enum SyncPacket: Equatable, Sendable {
    /// A whole signed record, as its JSON (a `SignedRecord<Body>` encoding).
    case inline(recordJSON: Data)
    /// `scopeWire` is `Scope.wire`; `recordID` 32 bytes; `sender` the sender's 16-byte identity hash;
    /// `kind` is `RecordKind.rawValue`.
    case nudge(scopeWire: String, recordID: Data, sender: Data, kind: String)

    /// `ReTiCA.Packet.encryptedMDU`: the plaintext cap of one encrypted single-destination packet.
    public static let maxPlaintext = 383
    public static let version: UInt8 = 0x01
    static let inlineType: UInt8 = 0
    static let nudgeType: UInt8 = 1
    static let recordIDLength = 32
    static let identityLength = 16
    static let publicKeyLength = 64
    static let signatureLength = 64

    /// The packet's plaintext for ONE recipient, or nil if it would exceed `maxPlaintext` or a field
    /// is malformed (an inline record that does not verify, an over-long scope or kind).
    /// `sign` is the sender identity's Ed25519 signer (used for nudges only);
    /// `recipientSyncHash` the recipient's 16-byte `reticasocial.sync` destination hash.
    public func encoded(signingWith sign: (Data) -> Data, recipientSyncHash: Data) -> Data? {
        let out: Data
        switch self {
        case let .inline(recordJSON):
            guard let wire = InlineRecord(recordJSON: recordJSON), wire.verifiedJSON() != nil else { return nil }
            out = Data([Self.version, Self.inlineType]) + wire.packed()
        case let .nudge(scopeWire, recordID, sender, kind):
            guard recipientSyncHash.count == Self.identityLength,
                  let body = Self.nudgeSigningBytes(scopeWire: scopeWire, recordID: recordID, sender: sender, kind: kind)
            else { return nil }
            let signature = sign(body + recipientSyncHash)
            guard signature.count == Self.signatureLength else { return nil }
            out = body + signature
        }
        guard out.count <= Self.maxPlaintext else { return nil }
        return out
    }

    /// Decodes and authenticates a packet addressed to me. nil for anything malformed, an unknown
    /// version or type, an inline record that does not verify, or a nudge whose signature does not
    /// verify for `mySyncHash` under the key `senderKey` returns for its sender (nil key: unknown
    /// sender, refused).
    public static func decode(_ plaintext: Data, mySyncHash: Data,
                              senderKey: (Data) -> Data?) -> SyncPacket? {
        let bytes = Data(plaintext)
        guard bytes.count >= 2, bytes.count <= maxPlaintext, bytes[0] == version else { return nil }
        switch bytes[1] {
        case inlineType:
            guard let wire = InlineRecord(packed: bytes.dropFirst(2)), let json = wire.verifiedJSON() else { return nil }
            return .inline(recordJSON: json)
        case nudgeType:
            var reader = Reader(bytes)
            reader.skip(2)
            guard let scopeLength = reader.u8(), let scopeBytes = reader.take(Int(scopeLength)),
                  let scopeWire = String(data: scopeBytes, encoding: .utf8),
                  let recordID = reader.take(recordIDLength),
                  let sender = reader.take(identityLength),
                  let kindLength = reader.u8(), let kindBytes = reader.take(Int(kindLength)),
                  let kind = String(data: kindBytes, encoding: .utf8),
                  let signature = reader.take(signatureLength), reader.isAtEnd,
                  mySyncHash.count == identityLength,
                  let signed = nudgeSigningBytes(scopeWire: scopeWire, recordID: recordID, sender: sender, kind: kind),
                  signed == bytes.prefix(bytes.count - signatureLength),
                  let keyBytes = senderKey(sender),
                  let key = Identity(publicKey: keyBytes), key.hash == sender,
                  key.validate(signature: signature, message: signed + mySyncHash)
            else { return nil }
            return .nudge(scopeWire: scopeWire, recordID: recordID, sender: sender, kind: kind)
        default:
            return nil
        }
    }

    /// Version, type and the nudge fields: everything the signature covers except the recipient.
    static func nudgeSigningBytes(scopeWire: String, recordID: Data, sender: Data, kind: String) -> Data? {
        let scope = Data(scopeWire.utf8), kindBytes = Data(kind.utf8)
        guard (1...255).contains(scope.count), (1...255).contains(kindBytes.count),
              recordID.count == recordIDLength, sender.count == identityLength
        else { return nil }
        var out = Data([version, nudgeType, UInt8(scope.count)])
        out += scope
        out += recordID
        out += sender
        out.append(UInt8(kindBytes.count))
        out += kindBytes
        return out
    }
}

// MARK: - Inline record

/// The fields of a signed record that travel inline. The body is kept in canonical JSON form.
struct InlineRecord: Equatable {
    var authorPublicKey: Data
    var scopeWire: String
    var kind: String
    var issuedAt: UInt64
    var canonicalBody: Data
    var signature: Data

    /// The record JSON's fields as `SignedRecord` encodes them (`Data` as base64, hashes as hex).
    private struct RecordJSON: Codable {
        var id: String
        var author: String
        var authorPublicKey: Data
        var scope: String
        var kind: String
        var issuedAt: UInt64
        var body: PacketJSONValue
        var signature: Data
    }

    init?(recordJSON: Data) {
        guard let record = try? JSONDecoder().decode(RecordJSON.self, from: recordJSON),
              let body = try? Self.canonical(record.body)
        else { return nil }
        authorPublicKey = record.authorPublicKey
        scopeWire = record.scope
        kind = record.kind
        issuedAt = record.issuedAt
        canonicalBody = body
        signature = record.signature
    }

    init?(packed: Data) {
        guard case let .array(items)? = MsgPack.decodeValue(Data(packed)), items.count == 6,
              case let .bin(key) = items[0], key.count == SyncPacket.publicKeyLength,
              case let .string(scope) = items[1],
              case let .string(kind) = items[2],
              case let .uint(issuedAt) = items[3],
              case let .bin(body) = items[4],
              case let .bin(signature) = items[5], signature.count == SyncPacket.signatureLength
        else { return nil }
        authorPublicKey = key
        scopeWire = scope
        self.kind = kind
        self.issuedAt = issuedAt
        canonicalBody = body
        self.signature = signature
    }

    func packed() -> Data {
        MsgPack.encode(.array([
            .bin(authorPublicKey), .string(scopeWire), .string(kind), .uint(issuedAt),
            .bin(canonicalBody), .bin(signature),
        ]))
    }

    /// `SignedRecord.preamble`, restated: `publicKey ‖ scope ‖ 0 ‖ kind ‖ 0 ‖ issuedAt(BE) ‖ body`.
    var preamble: Data {
        var data = authorPublicKey
        data.append(contentsOf: Array(scopeWire.utf8))
        data.append(0x00)
        data.append(contentsOf: Array(kind.utf8))
        data.append(0x00)
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8(truncatingIfNeeded: issuedAt >> UInt64(shift)))
        }
        data.append(canonicalBody)
        return data
    }

    /// The record's JSON if the record verifies (key binds the author, signature over the preamble),
    /// else nil. The body must already be canonical: re-canonicalizing it must give the same bytes.
    func verifiedJSON() -> Data? {
        guard let key = Identity(publicKey: authorPublicKey),
              let body = try? JSONDecoder().decode(PacketJSONValue.self, from: canonicalBody),
              (try? Self.canonical(body)) == canonicalBody
        else { return nil }
        let preamble = preamble
        guard key.validate(signature: signature, message: preamble) else { return nil }
        let record = RecordJSON(
            id: hex(Data(SHA256.hash(data: preamble))),
            author: hex(key.hash),
            authorPublicKey: authorPublicKey,
            scope: scopeWire,
            kind: kind,
            issuedAt: issuedAt,
            body: body,
            signature: signature
        )
        return try? Self.canonical(record)
    }

    /// The same encoding as SocialKernel's `CanonicalJSON`.
    static func canonical<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}

private func hex(_ bytes: Data) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
}

/// Byte reader for the nudge layout.
private struct Reader {
    private let bytes: [UInt8]
    private var index = 0
    init(_ data: Data) { bytes = [UInt8](data) }
    var isAtEnd: Bool { index == bytes.count }
    mutating func skip(_ n: Int) { index = min(bytes.count, index + n) }
    mutating func u8() -> UInt8? {
        guard index < bytes.count else { return nil }
        defer { index += 1 }
        return bytes[index]
    }
    mutating func take(_ n: Int) -> Data? {
        guard n >= 0, index + n <= bytes.count else { return nil }
        defer { index += n }
        return Data(bytes[index..<index + n])
    }
}

/// Copy of SocialKernel's `JSONValue` (SocialNotify cannot import SocialKernel): any JSON value, kept
/// with enough fidelity that canonical re-encoding reproduces the canonical bytes it came from.
enum PacketJSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    case string(String)
    case array([PacketJSONValue])
    case object([String: PacketJSONValue])

    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    init(from decoder: any Decoder) throws {
        if let keyed = try? decoder.container(keyedBy: Key.self) {
            var object: [String: PacketJSONValue] = [:]
            for key in keyed.allKeys {
                object[key.stringValue] = try keyed.decode(PacketJSONValue.self, forKey: key)
            }
            self = .object(object)
            return
        }
        if var unkeyed = try? decoder.unkeyedContainer() {
            var array: [PacketJSONValue] = []
            while !unkeyed.isAtEnd {
                array.append(try unkeyed.decode(PacketJSONValue.self))
            }
            self = .array(array)
            return
        }
        let single = try decoder.singleValueContainer()
        if single.decodeNil() {
            self = .null
        } else if let value = try? single.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? single.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? single.decode(UInt64.self) {
            self = .uint(value)
        } else if let value = try? single.decode(Double.self) {
            self = .double(value)
        } else {
            self = .string(try single.decode(String.self))
        }
    }

    func encode(to encoder: any Encoder) throws {
        switch self {
        case .null:
            var single = encoder.singleValueContainer()
            try single.encodeNil()
        case let .bool(value):
            var single = encoder.singleValueContainer()
            try single.encode(value)
        case let .int(value):
            var single = encoder.singleValueContainer()
            try single.encode(value)
        case let .uint(value):
            var single = encoder.singleValueContainer()
            try single.encode(value)
        case let .double(value):
            var single = encoder.singleValueContainer()
            try single.encode(value)
        case let .string(value):
            var single = encoder.singleValueContainer()
            try single.encode(value)
        case let .array(values):
            var unkeyed = encoder.unkeyedContainer()
            for value in values { try unkeyed.encode(value) }
        case let .object(object):
            var keyed = encoder.container(keyedBy: Key.self)
            for (key, value) in object {
                try keyed.encode(value, forKey: Key(stringValue: key))
            }
        }
    }
}

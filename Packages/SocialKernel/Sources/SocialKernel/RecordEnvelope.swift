import Foundation

/// A verified record with its body type erased, for storage and sync. `bytes` is the record's JSON
/// (a `SignedRecord<Body>` encoding).
///
/// Every public way to make one checks the signature, except `init?(storedBytes:)`, which is for
/// rows the record store verified when it appended them.
public struct RecordEnvelope: Equatable, Sendable {
    public let id: RecordID
    public let author: IdentityHash
    public let scope: Scope
    public let kind: RecordKind
    public let issuedAt: UInt64
    public let bytes: Data

    private init(header: SignedRecord<JSONValue>, bytes: Data) {
        id = header.id
        author = header.author
        scope = header.scope
        kind = header.kind
        issuedAt = header.issuedAt
        self.bytes = bytes
    }

    /// nil unless `bytes` decodes as a record and `verify()` holds. The body is checked in its
    /// canonical form, so key order and escaped slashes in `bytes` do not matter.
    public init?(verifying bytes: Data) {
        guard let record = try? JSONDecoder().decode(SignedRecord<JSONValue>.self, from: bytes),
              record.verify()
        else { return nil }
        self.init(header: record, bytes: bytes)
    }

    /// Wraps a typed record. nil unless it verifies.
    public init?<Body>(_ record: SignedRecord<Body>) {
        guard record.verify(), let bytes = try? CanonicalJSON.encode(record) else { return nil }
        guard let header = try? JSONDecoder().decode(SignedRecord<JSONValue>.self, from: bytes) else { return nil }
        self.init(header: header, bytes: bytes)
    }

    /// Decodes the header WITHOUT checking the signature. Only for bytes the record store verified
    /// when it appended them.
    public init?(storedBytes bytes: Data) {
        guard let header = try? JSONDecoder().decode(SignedRecord<JSONValue>.self, from: bytes) else { return nil }
        self.init(header: header, bytes: bytes)
    }

    /// The typed record, or nil if the body does not decode as `Body` or the typed record does
    /// not verify (for example, a `Body` that drops fields the author signed).
    public func decode<Body>(_: Body.Type) -> SignedRecord<Body>? {
        guard let record = try? JSONDecoder().decode(SignedRecord<Body>.self, from: bytes),
              record.id == id,
              record.verify()
        else { return nil }
        return record
    }
}

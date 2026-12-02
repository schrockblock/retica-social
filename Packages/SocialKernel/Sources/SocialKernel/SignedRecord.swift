import Foundation
import CryptoKit
import ReTiCA

/// The unit of shared state: a signed, content-addressed, self-certifying record. It carries the
/// author's 64-byte public key, so any peer can verify it end to end with no key directory and no
/// server. Adapted from Nbhd's `SignedRecord`, with Nbhd's community and topic replaced by one
/// `scope` and a `kind`.
///
/// Preamble (hashed into `id`, signed into `signature`):
/// `authorPublicKey ‖ utf8(scope.wire) ‖ 0x00 ‖ utf8(kind.rawValue) ‖ 0x00 ‖ issuedAt (u64 BE) ‖ CanonicalJSON(body)`.
public struct SignedRecord<Body: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    /// SHA-256 of the preamble.
    public let id: RecordID
    /// The author's `Identity.hash`.
    public let author: IdentityHash
    /// X25519 (32) ‖ Ed25519 (32). Self-certifying: `verify` checks it hashes to `author`.
    public let authorPublicKey: Data
    public let scope: Scope
    public let kind: RecordKind
    /// Milliseconds since 1970, by the author's clock.
    public let issuedAt: UInt64
    public let body: Body
    /// Ed25519 over the preamble.
    public let signature: Data

    /// Internal so tests can craft tampered and forged records; production code builds records
    /// only through `Signer.sign`.
    init(
        id: RecordID,
        author: IdentityHash,
        authorPublicKey: Data,
        scope: Scope,
        kind: RecordKind,
        issuedAt: UInt64,
        body: Body,
        signature: Data
    ) {
        self.id = id
        self.author = author
        self.authorPublicKey = authorPublicKey
        self.scope = scope
        self.kind = kind
        self.issuedAt = issuedAt
        self.body = body
        self.signature = signature
    }

    /// The exact bytes that are hashed (to `id`) and signed (to `signature`).
    static func preamble(
        authorPublicKey: Data,
        scope: Scope,
        kind: RecordKind,
        issuedAt: UInt64,
        body: Body
    ) throws -> Data {
        var data = Data()
        data.append(authorPublicKey)
        data.append(contentsOf: Array(scope.wire.utf8))
        data.append(0x00)
        data.append(contentsOf: Array(kind.rawValue.utf8))
        data.append(0x00)
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8(truncatingIfNeeded: issuedAt >> UInt64(shift)))
        }
        data.append(try CanonicalJSON.encode(body))
        return data
    }

    /// Build and sign a record with a full (private-key-bearing) identity.
    static func sign(
        body: Body,
        scope: Scope,
        kind: RecordKind,
        issuedAt: UInt64,
        with identity: Identity
    ) throws -> SignedRecord {
        let preamble = try preamble(
            authorPublicKey: identity.publicKey, scope: scope, kind: kind, issuedAt: issuedAt, body: body)
        return SignedRecord(
            id: RecordID(unchecked: Data(SHA256.hash(data: preamble))),
            author: IdentityHash(unchecked: identity.hash),
            authorPublicKey: identity.publicKey,
            scope: scope,
            kind: kind,
            issuedAt: issuedAt,
            body: body,
            signature: identity.sign(preamble)
        )
    }

    /// Verifies the record with no external inputs:
    /// 1. the public key hashes to the claimed author (identity binding),
    /// 2. the id is the hash of the recomputed preamble (content-address integrity),
    /// 3. the signature is valid over that preamble under the author's key.
    public func verify() -> Bool {
        guard let key = Identity(publicKey: authorPublicKey) else { return false }
        guard key.hash == author.bytes else { return false }
        guard let preamble = try? Self.preamble(
            authorPublicKey: authorPublicKey, scope: scope, kind: kind, issuedAt: issuedAt, body: body)
        else { return false }
        guard Data(SHA256.hash(data: preamble)) == id.bytes else { return false }
        return key.validate(signature: signature, message: preamble)
    }
}

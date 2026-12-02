import Foundation
import Testing
import ReTiCA
@testable import SocialKernel

struct Note: Codable, Equatable, Sendable {
    var text: String
    var link: String
    var count: Int
    var ratio: Double
}

private let note = Note(text: "hello", link: "https://example.org/a/b", count: 3, ratio: 0.5)

private func hash(_ byte: UInt8) -> IdentityHash {
    IdentityHash(unchecked: Data(repeating: byte, count: 16))
}

/// Rebuilds a record with one field replaced, keeping every other field (signature included).
private func tampered<Body>(
    _ r: SignedRecord<Body>,
    author: IdentityHash? = nil,
    authorPublicKey: Data? = nil,
    scope: Scope? = nil,
    kind: RecordKind? = nil,
    issuedAt: UInt64? = nil,
    body: Body? = nil,
    signature: Data? = nil
) -> SignedRecord<Body> {
    SignedRecord(
        id: r.id,
        author: author ?? r.author,
        authorPublicKey: authorPublicKey ?? r.authorPublicKey,
        scope: scope ?? r.scope,
        kind: kind ?? r.kind,
        issuedAt: issuedAt ?? r.issuedAt,
        body: body ?? r.body,
        signature: signature ?? r.signature
    )
}

@Suite struct SignedRecordTests {
    let signer = Signer.ephemeral()

    func signed(scope: Scope? = nil) throws -> SignedRecord<Note> {
        try signer.sign(note, kind: .post, scope: scope ?? .publicLog(signer.identity), issuedAt: 1_764_547_200_000)
    }

    @Test func signThenVerify() throws {
        let record = try signed()
        #expect(record.verify())
        #expect(record.author == signer.identity)
        #expect(record.authorPublicKey == signer.publicKey)
        #expect(record.id.bytes.count == 32)
        #expect(record.signature.count == 64)
    }

    @Test func tamperedBodyFails() throws {
        var other = note
        other.text = "goodbye"
        #expect(!tampered(try signed(), body: other).verify())
    }

    @Test func tamperedScopeFails() throws {
        #expect(!tampered(try signed(), scope: .circle(CircleID.random())).verify())
    }

    @Test func tamperedKindFails() throws {
        #expect(!tampered(try signed(), kind: .comment).verify())
    }

    @Test func tamperedIssuedAtFails() throws {
        let record = try signed()
        #expect(!tampered(record, issuedAt: record.issuedAt + 1).verify())
    }

    @Test func tamperedSignatureFails() throws {
        let record = try signed()
        var signature = record.signature
        signature[0] ^= 0x01
        #expect(!tampered(record, signature: signature).verify())
    }

    /// A valid signature by key K, claiming an author that is not K's hash.
    @Test func authorNotMatchingKeyFails() throws {
        let record = try signed()
        let stranger = Signer.ephemeral()
        #expect(!tampered(record, author: stranger.identity).verify())
    }

    /// Someone re-signs a record under their own key but claims another author.
    @Test func forgedAuthorWithOwnValidSignatureFails() throws {
        let victim = Signer.ephemeral()
        let forger = Signer.ephemeral()
        let forged = try forger.sign(note, kind: .post, scope: .publicLog(victim.identity), issuedAt: 1)
        #expect(forged.verify())
        #expect(!tampered(forged, author: victim.identity).verify())
    }

    @Test func reorderedKeysAndEscapedSlashesKeepIDAndVerify() throws {
        let record = try signed()
        guard let envelope = RecordEnvelope(record) else {
            Issue.record("envelope did not verify")
            return
        }
        let canonicalBody = String(decoding: try CanonicalJSON.encode(note), as: UTF8.self)
        #expect(canonicalBody == #"{"count":3,"link":"https://example.org/a/b","ratio":0.5,"text":"hello"}"#)
        let variantBody = #"{"text":"hello","ratio":0.5,"link":"https:\/\/example.org\/a\/b","count":3}"#
        let original = String(decoding: envelope.bytes, as: UTF8.self)
        let variant = original.replacingOccurrences(of: canonicalBody, with: variantBody)
        #expect(variant != original)

        let reencoded = try #require(RecordEnvelope(verifying: Data(variant.utf8)))
        #expect(reencoded.id == record.id)
        let typed = try #require(reencoded.decode(Note.self))
        #expect(typed.id == record.id)
        #expect(typed.body == note)
        #expect(typed.verify())
    }

    @Test func envelopeOfTamperedRecordIsNil() throws {
        let record = try signed()
        let bytes = try CanonicalJSON.encode(record)
        #expect(RecordEnvelope(verifying: bytes) != nil)

        var other = note
        other.count = 4
        let forgedBytes = try CanonicalJSON.encode(tampered(record, body: other))
        #expect(RecordEnvelope(verifying: forgedBytes) == nil)
        #expect(RecordEnvelope(tampered(record, body: other)) == nil)
        #expect(RecordEnvelope(verifying: Data("not json".utf8)) == nil)
    }

    @Test func envelopeCarriesHeaderAndDecodes() throws {
        let circle = CircleID.random()
        let record = try signed(scope: .circle(circle))
        let envelope = try #require(RecordEnvelope(record))
        #expect(envelope.id == record.id)
        #expect(envelope.author == signer.identity)
        #expect(envelope.scope == .circle(circle))
        #expect(envelope.kind == .post)
        #expect(envelope.issuedAt == record.issuedAt)
        #expect(envelope.decode(Note.self) == record)
        #expect(envelope.decode(ProfileBody.self) == nil)
    }

    @Test func directScopeIsUnordered() {
        let a = hash(0x01), b = hash(0xFE)
        #expect(Scope.direct(a, b) == Scope.direct(b, a))
        #expect(Scope.direct(a, b).hashValue == Scope.direct(b, a).hashValue)
        #expect(Scope.direct(b, a).wire == "d:\(a.hex):\(b.hex)")
        #expect(Scope.direct(a, b) != Scope.direct(a, hash(0x02)))
    }

    @Test(arguments: [
        Scope.publicLog(IdentityHash(unchecked: Data(repeating: 0xAB, count: 16))),
        Scope.circle(CircleID(unchecked: Data(repeating: 0x0C, count: 16))),
        Scope.direct(IdentityHash(unchecked: Data(repeating: 0x09, count: 16)),
                     IdentityHash(unchecked: Data(repeating: 0x02, count: 16))),
    ])
    func scopeWireRoundTrips(scope: Scope) throws {
        #expect(Scope(wire: scope.wire) == scope)
        let json = try JSONEncoder().encode(scope)
        #expect(try JSONDecoder().decode(Scope.self, from: json) == scope)
    }

    @Test func scopeWireRejectsMalformed() {
        let a = hash(0x01), b = hash(0x02)
        #expect(Scope(wire: "d:\(b.hex):\(a.hex)") == nil)   // parties out of order
        #expect(Scope(wire: "d:\(a.hex):\(a.hex)") == nil)   // one party twice
        #expect(Scope(wire: "p:\(hash(0xAB).hex.uppercased())") == nil)   // one wire form only
        #expect(Scope(wire: "x:\(a.hex)") == nil)
        #expect(Scope(wire: "p:abc") == nil)
    }

    @Test func directScopeSignsTheSameEitherWay() throws {
        let other = Signer.ephemeral()
        let one = try signer.sign(note, kind: .friendRequest, scope: .direct(signer.identity, other.identity), issuedAt: 5)
        let two = try signer.sign(note, kind: .friendRequest, scope: .direct(other.identity, signer.identity), issuedAt: 5)
        #expect(one.id == two.id)
    }

    @Test func circleIDsAreRandom() {
        #expect(CircleID.random() != CircleID.random())
    }
}

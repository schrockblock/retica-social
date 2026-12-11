import Foundation
import CryptoKit
import Testing
import SocialKernel

/// A photo for transfer tests: its tiers are made-up bytes (nothing here decodes an image), named
/// and hashed as a real post names them.
struct TestPhoto: Sendable {
    var item: MediaItem
    /// The bytes of each tier, by tier name.
    var bytes: [String: Data]

    /// `tiers`: name and byte count of each tier. `seed` makes the bytes (and so the hashes) differ
    /// between photos.
    init(seed: UInt8, tiers: [(String, Int)] = [("thumb", 200), ("screen", 2_000), ("full", 5_000)]) {
        var bytes: [String: Data] = [:]
        var mediaTiers: [MediaTier] = []
        for (name, count) in tiers {
            let nameSalt = name.utf8.reduce(UInt64(7)) { $0 &* 31 &+ UInt64($1) }
            var state = ((UInt64(seed) &+ 1) &* 0x9E37_79B9_7F4A_7C15 ^ nameSalt) | 1
            let data = Data((0..<count).map { _ in
                state ^= state << 13
                state ^= state >> 7
                state ^= state << 17
                return UInt8(truncatingIfNeeded: state >> 24)
            })
            bytes[name] = data
            mediaTiers.append(MediaTier(name: name, hash: Data(SHA256.hash(data: data)), size: count, type: MediaTier.jpeg))
        }
        self.bytes = bytes
        item = MediaItem(w: 400, h: 300, ph: Data([1, 2, 3, 4]), tiers: mediaTiers)
    }

    func hash(_ tier: String) -> BlobID { item.tier(tier)?.hash ?? Data() }
    func data(_ tier: String) -> Data { bytes[tier] ?? Data() }
}

/// A signed post carrying `photos`.
func photoPost(_ photos: [TestPhoto], text: String = "", by signer: Signer, scope: SocialKernel.Scope,
               at issuedAt: UInt64 = 1_800_000_000_000) throws -> RecordEnvelope {
    try #require(RecordEnvelope(try signer.sign(PostBody(text: text, media: photos.map(\.item)), kind: .post,
                                                scope: scope, issuedAt: issuedAt)))
}

/// `owner`'s roster for `circle`.
func rosterEnvelope(_ owner: Signer, _ circle: CircleID, _ members: [Signer], kind: CircleKind = .group,
                    revision: UInt64 = 1, nonce: CircleNonce?) throws -> RecordEnvelope {
    try #require(RecordEnvelope(try owner.sign(
        RosterBody(circle: circle, kind: kind, name: "Hill Street", members: members.map(\.identity),
                   revision: revision, nonce: nonce),
        kind: .roster, scope: .circle(circle), issuedAt: 1_700_000_000_000 + revision)))
}

/// `author`'s retract of `post`, in the post's scope.
func retractRecord(of post: RecordEnvelope, by author: Signer, at issuedAt: UInt64 = 1_800_000_001_000) throws -> RecordEnvelope {
    try #require(RecordEnvelope(try author.sign(RetractBody(target: post.id), kind: .retract, scope: post.scope,
                                                issuedAt: issuedAt)))
}

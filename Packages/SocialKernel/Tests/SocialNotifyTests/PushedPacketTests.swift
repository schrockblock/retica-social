import Foundation
import Testing
import ReTiCA
@testable import SocialNotify

/// `PushedPacket.decode`: only DATA packets to MY `reticasocial.sync` that decrypt with my
/// identity, then `SyncPacket.decode` (inline verified; nudge verified with the snapshot's key).
@Suite struct PushedPacketTests {
    typealias F = NotifyFixture

    func groupPost(by sender: Identity = F.ada) throws -> (json: Data, plaintext: Data) {
        let scope = F.circle(F.group)
        let json = try F.record(F.Post(text: "hello"), kind: "post", scope: scope, by: sender)
        return (json, try F.plaintext(json, by: sender, nudge: false, kind: "post", scope: scope))
    }

    /// `plaintext` in a DATA packet to `recipient`'s sync destination, NOT encrypted: the header of
    /// a real packet followed by the plaintext as its payload.
    func clearPacket(_ plaintext: Data, to recipient: Identity) throws -> Data {
        let encrypted = try F.raw(plaintext, to: recipient)
        let header = encrypted.prefix(encrypted.count - (try #require(Packet(raw: encrypted))).payload.count)
        let clear = header + plaintext
        #expect(Packet(raw: clear)?.payload == plaintext)
        return clear
    }

    @Test func nudgeFromAKnownKeyDecodesAndFromAnUnknownOneDoesNot() throws {
        let scope = F.circle(F.group)
        let json = try F.record(F.Post(text: "hello"), kind: "post", scope: scope, by: F.ada)
        let raw = try F.raw(try F.plaintext(json, by: F.ada, nudge: true, kind: "post", scope: scope))
        guard case let .nudge(wire, _, sender, kind)? = PushedPacket.decode(raw: raw, identity: F.me, snapshot: F.snapshot)
        else { Issue.record("nudge did not decode"); return }
        #expect(wire == scope)
        #expect(sender == F.ada.hash)
        #expect(kind == "post")
        var withoutKey = F.snapshot
        withoutKey.keys[F.hex(F.ada.hash)] = nil
        #expect(PushedPacket.decode(raw: raw, identity: F.me, snapshot: withoutKey) == nil)
    }

    @Test func packetForAnotherPersonsDestinationIsRefused() throws {
        let (_, plaintext) = try groupPost()
        let someoneElse = Identity()
        let raw = try F.raw(plaintext, to: someoneElse)
        #expect(PushedPacket.decode(raw: raw, identity: F.me, snapshot: F.snapshot) == nil)
        // The rightful recipient accepts it.
        #expect(PushedPacket.decode(raw: raw, identity: someoneElse, snapshot: F.snapshot) != nil)
        // Sent to someone else in the clear: only the destination check refuses it before decryption.
        #expect(PushedPacket.decode(raw: try clearPacket(plaintext, to: someoneElse), identity: F.me,
                                    snapshot: F.snapshot) == nil)
    }

    /// Same key, ReticaMsgr's `lxmf.delivery`: my key decrypts it, so only the destination check
    /// keeps it out.
    @Test func packetForMyLXMFDestinationIsRefused() throws {
        let (_, plaintext) = try groupPost()
        let raw = try F.raw(plaintext, appName: "lxmf", aspects: ["delivery"])
        #expect(PushedPacket.decode(raw: raw, identity: F.me, snapshot: F.snapshot) == nil)
    }

    /// Addressed to my sync destination but not decryptable with my key: a tampered token, and a
    /// valid sync packet sent in the clear (it would decode if decryption were skipped).
    @Test func packetThatDoesNotDecryptIsRefused() throws {
        let (_, plaintext) = try groupPost()
        var tampered = try F.raw(plaintext)
        tampered[tampered.count - 1] ^= 0x01         // the token's HMAC no longer matches
        #expect(Packet(raw: tampered) != nil)
        #expect(PushedPacket.decode(raw: tampered, identity: F.me, snapshot: F.snapshot) == nil)

        let clear = try clearPacket(plaintext, to: F.me)
        #expect(SyncPacket.decode(plaintext, mySyncHash: SocialSyncDestination.hash(forIdentityHash: F.me.hash),
                                  senderKey: { _ in nil }) != nil)
        #expect(PushedPacket.decode(raw: clear, identity: F.me, snapshot: F.snapshot) == nil)
    }
}

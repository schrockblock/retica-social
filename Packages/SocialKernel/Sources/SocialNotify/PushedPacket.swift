import Foundation
import ReTiCA
import ReTiCAPushCore

/// A raw Reticulum packet delivered by push (the extension's payload or the app's drained inbox),
/// read as a `SyncPacket`. Modelled on Nbhd's `PushedNudge`.
public enum PushedPacket {
    /// The sync packet in `raw` iff it is a DATA packet to a single destination that is `identity`'s
    /// own `reticasocial.sync` destination, decrypts with `identity`, and decodes and authenticates
    /// as a `SyncPacket`: an inline record must verify; a nudge must be signed for my sync hash by a
    /// sender whose public key `snapshot.keys` holds (no snapshot, or no key: nil).
    ///
    /// The destination check matters: the same key also owns ReticaMsgr's `lxmf.delivery` and
    /// Nbhd's `nbhd.sync`, and decryption alone would accept packets sent there.
    /// Decrypts with the identity key only, not a ratchet ring.
    public static func decode(raw: Data, identity: Identity, snapshot: NotifySnapshot?) -> SyncPacket? {
        let mine = SocialSyncDestination.hash(forIdentityHash: identity.hash)
        guard let packet = Packet(raw: raw),
              packet.packetType == .data,
              packet.destinationType == .single,
              packet.destinationHash == mine,
              let plaintext = identity.decrypt(packet.payload)
        else { return nil }
        let keys = snapshot?.keys ?? [:]
        return SyncPacket.decode(plaintext, mySyncHash: mine, senderKey: { keys[$0.pushHex] })
    }
}

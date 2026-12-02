import Foundation
import ReTiCA

/// ReticaSocial's own Reticulum destination, `<identity>.reticasocial.sync`. The app syncs here,
/// never on `lxmf.delivery`, which belongs to the messaging app sharing this identity.
public enum SocialSyncDestination {
    /// The 16-byte `reticasocial.sync` destination hash for the identity with this 16-byte hash.
    public static func hash(forIdentityHash identityHash: Data) -> Data {
        Data(Destination.hash(identityHash: identityHash, appName: SocialConfig.appName, aspects: SocialConfig.aspects))
    }

    /// Announce filter (RNS aspect_filter semantics: a recomputed-hash destination check, not a
    /// payload heuristic). `announcedHash` is a ReticaSocial peer only if it is exactly
    /// `identityHash`'s `reticasocial.sync` hash. Returns the identity hash. Rejects the same
    /// identity's `lxmf.delivery` announce and everything else.
    public static func reachablePeer(announcedHash: Data, identityHash: Data?) -> Data? {
        guard let identityHash, announcedHash == hash(forIdentityHash: identityHash) else { return nil }
        return identityHash
    }
}

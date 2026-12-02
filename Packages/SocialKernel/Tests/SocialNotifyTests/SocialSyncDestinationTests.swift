import Foundation
import Testing
import ReTiCA
@testable import SocialNotify

@Suite struct SocialSyncDestinationTests {
    let identity = Identity()

    @Test func hashIsTheReticasocialSyncDestination() throws {
        let expected = try #require(
            Destination(kind: .single, direction: .in, appName: "reticasocial", aspects: ["sync"], identity: identity)
        ).hash
        #expect(SocialSyncDestination.hash(forIdentityHash: identity.hash) == expected)
        #expect(SocialSyncDestination.hash(forIdentityHash: identity.hash).count == 16)
    }

    @Test func hashIsNotTheLXMFDeliveryDestination() throws {
        let lxmf = try #require(
            Destination(kind: .single, direction: .in, appName: "lxmf", aspects: ["delivery"], identity: identity)
        ).hash
        #expect(SocialSyncDestination.hash(forIdentityHash: identity.hash) != lxmf)
    }

    @Test func reachablePeerOnlyForTheMatchingAnnounce() throws {
        // Derived independently of SocialSyncDestination, as a peer's announce would be.
        let sync = try #require(
            Destination(kind: .single, direction: .in, appName: "reticasocial", aspects: ["sync"], identity: identity)
        ).hash
        let lxmf = try #require(
            Destination(kind: .single, direction: .in, appName: "lxmf", aspects: ["delivery"], identity: identity)
        ).hash
        let otherSync = SocialSyncDestination.hash(forIdentityHash: Identity().hash)

        #expect(SocialSyncDestination.reachablePeer(announcedHash: sync, identityHash: identity.hash) == identity.hash)
        #expect(SocialSyncDestination.reachablePeer(announcedHash: lxmf, identityHash: identity.hash) == nil)
        #expect(SocialSyncDestination.reachablePeer(announcedHash: otherSync, identityHash: identity.hash) == nil)
        #expect(SocialSyncDestination.reachablePeer(announcedHash: sync, identityHash: nil) == nil)
    }

    @Test func configValues() {
        #expect(SocialConfig.appName == "reticasocial")
        #expect(SocialConfig.aspects == ["sync"])
        #expect(SocialConfig.pushAspects == ["reticasocial", "sync"])
        #expect(SocialConfig.keychainService == "reticulum.identity")
        #expect(SocialConfig.keychainAccessGroup == "HK6WSAR793.co.lithobyte.reticulum.identity")
        #expect(SocialConfig.bundleID == "co.lithobyte.ReticaSocial")
        #expect(SocialConfig.appGroupID == "group.co.lithobyte.ReticaSocial")
    }
}

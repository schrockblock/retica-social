import Foundation
import Testing
import ReTiCA
import ReTiCAKeychain
import SocialKernel
@testable import SocialStore

/// Every test uses `InMemoryKeychain`; none reaches the real keychain.
@Suite struct LaunchIdentityTests {
    let keychain = InMemoryKeychain()
    let shared = SocialIdentityKeychain.shared

    func plant(_ identity: Identity) throws {
        keychain.set(try #require(identity.privateKey), at: shared)
    }

    @Test func sharedLocationIsTheReticulumIdentityItem() {
        #expect(shared.service == "reticulum.identity")
        #expect(shared.accessGroup == "HK6WSAR793.co.lithobyte.reticulum.identity")
    }

    @Test func mintsOnlyWhenKeychainDatabaseAndAnchorAreAllEmpty() throws {
        let anchor = IdentityAnchor.inMemory()
        let outcome = LaunchIdentity.resolve(ops: keychain.ops, hasLocalData: false, anchor: anchor)
        guard case let .ready(signer) = outcome else {
            Issue.record("expected .ready, got \(outcome)")
            return
        }
        let stored = try #require(keychain.item(at: shared))
        #expect(Identity(privateKey: stored)?.hash == signer.identity.bytes)
        #expect(anchor.load() == signer.identity)
        #expect(keychain.addCount == 1)
    }

    @Test func emptyKeychainWithLocalDataIsMissing() {
        let outcome = LaunchIdentity.resolve(ops: keychain.ops, hasLocalData: true, anchor: .inMemory())
        #expect(outcome == .missing)
        #expect(keychain.addCount == 0)
        #expect(keychain.item(at: shared) == nil)
    }

    @Test func emptyKeychainWithAnAnchorIsMissing() {
        let anchor = IdentityAnchor.inMemory(Signer.ephemeral().identity)
        let outcome = LaunchIdentity.resolve(ops: keychain.ops, hasLocalData: false, anchor: anchor)
        #expect(outcome == .missing)
        #expect(keychain.addCount == 0)
        #expect(keychain.item(at: shared) == nil)
    }

    @Test func identityDifferentFromTheAnchorIsReplaced() throws {
        let present = Identity()
        try plant(present)
        let expected = Signer.ephemeral().identity
        let anchor = IdentityAnchor.inMemory(expected)
        let outcome = LaunchIdentity.resolve(ops: keychain.ops, hasLocalData: true, anchor: anchor)
        #expect(outcome == .replaced(expected: expected))
        #expect(anchor.load() == expected)
        #expect(keychain.item(at: shared) == present.privateKey)
    }

    @Test func identityMatchingTheAnchorIsReady() throws {
        let present = Identity()
        try plant(present)
        let anchor = IdentityAnchor.inMemory(Signer(present).identity)
        #expect(LaunchIdentity.resolve(ops: keychain.ops, hasLocalData: true, anchor: anchor) == .ready(Signer(present)))
    }

    @Test(arguments: [false, true])
    func keychainErrorFailsWithoutMinting(hasLocalData: Bool) {
        keychain.failRead(at: shared, status: -25308)
        let outcome = LaunchIdentity.resolve(ops: keychain.ops, hasLocalData: hasLocalData, anchor: .inMemory())
        guard case .failed = outcome else {
            Issue.record("expected .failed, got \(outcome)")
            return
        }
        #expect(keychain.addCount == 0)
    }

    @Test(arguments: [false, true])
    func identityAlreadySharedIsLoadedNotReplaced(hasLocalData: Bool) throws {
        let present = Identity()
        try plant(present)
        let anchor = IdentityAnchor.inMemory()
        let outcome = LaunchIdentity.resolve(ops: keychain.ops, hasLocalData: hasLocalData, anchor: anchor)
        #expect(outcome == .ready(Signer(present)))
        #expect(keychain.item(at: shared) == present.privateKey)
        #expect(Identity(privateKey: try #require(keychain.item(at: shared)))?.hash == present.hash)
        #expect(keychain.addCount == 0)
        #expect(anchor.load() == Signer(present).identity)
    }

    @Test func loadWithoutMintPermissionNeverMints() {
        #expect(SocialIdentityKeychain.load(ops: keychain.ops, mayMint: false) == .missing)
        #expect(keychain.addCount == 0)
    }

    @Test func testHostDetection() {
        #expect(LaunchIdentity.isTestHost(["XCTestConfigurationFilePath": "/x"]))
        #expect(LaunchIdentity.isTestHost(["RETICASOCIAL_TEST_HOST": "1"]))
        #expect(!LaunchIdentity.isTestHost(["RETICASOCIAL_TEST_HOST": "0"]))
        #expect(!LaunchIdentity.isTestHost([:]))
    }
}

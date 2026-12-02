import Foundation
import Testing
import ReTiCA
@testable import SocialKernel

private func hex(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

/// The lxmf.delivery address hex, computed the way ReticaMsgr does (`lxmfAddressHex`).
private func address(_ identity: Identity) -> String {
    hex(LXMessage.deliveryHash(identityHash: identity.hash))
}

@Suite struct ContactURITests {
    let identity = Identity()
    let other = Identity()

    @Test func roundTrip() throws {
        let contact = try #require(ContactID(publicKey: identity.publicKey))
        #expect(contact.identity.bytes == identity.hash)
        #expect(contact.publicKey == identity.publicKey)
        let parsed = try #require(ContactID(uri: contact.uri))
        #expect(parsed == contact)
    }

    /// Same string ReticaMsgr's `ContactURI.encode` produces, so either app scans the other's code.
    @Test func uriMatchesReticaMsgrFormat() throws {
        let contact = try #require(ContactID(publicKey: identity.publicKey))
        let expected = "lxma://" + address(identity) + ":" + hex(identity.publicKey)
        #expect(contact.uri == expected)
        #expect(contact.uri.count == "lxma://".count + 32 + 1 + 128)
        #expect(ContactID(uri: expected) == contact)
    }

    @Test func lenientCaseWhitespaceAndDotSeparator() throws {
        let contact = try #require(ContactID(publicKey: identity.publicKey))
        #expect(ContactID(uri: "  \(contact.uri.uppercased())\n") == contact)
        let dotted = "lxma://" + address(identity) + "." + hex(identity.publicKey)
        #expect(ContactID(uri: dotted) == contact)
    }

    @Test func keyNotMatchingAddressIsRefused() {
        let forged = "lxma://" + address(identity) + ":" + hex(other.publicKey)
        #expect(ContactID.parse(forged) == .failure(.keyMismatch))
        #expect(ContactID(uri: forged) == nil)
    }

    @Test func malformedKeyIsRefused() {
        let short = "lxma://" + address(identity) + ":" + hex(identity.publicKey).dropLast(2)
        #expect(ContactID.parse(String(short)) == .failure(.keyMismatch))
        let notHex = "lxma://" + address(identity) + ":" + String(repeating: "z", count: 128)
        #expect(ContactID.parse(notHex) == .failure(.keyMismatch))
    }

    @Test(arguments: ["", "lxmf://", "lxmf@", "lxma://"])
    func addressWithoutKeyIsRefusedWithAReason(prefix: String) {
        let payload = prefix + address(identity)
        #expect(ContactID.parse(payload) == .failure(.noKey))
        #expect(ContactID(uri: payload) == nil)
        #expect(ContactID.ParseError.noKey.message
            == "This code has no key; ask them to show their ReticaSocial or ReticaMsgr code")
    }

    @Test func addressOnlyPrefixWithAKeyIsRefused() {
        let payload = "lxmf://" + address(identity) + ":" + hex(identity.publicKey)
        #expect(ContactID.parse(payload) == .failure(.notAContactCode))
    }

    @Test(arguments: ["", "hello", "lxma://", "lxma://zz:00", "https://example.org/a:b", "lxma://abcd"])
    func garbageIsRefused(payload: String) {
        #expect(ContactID.parse(payload) == .failure(.notAContactCode))
        #expect(ContactID(uri: payload) == nil)
    }

    @Test func invalidPublicKeyHasNoContactID() {
        #expect(ContactID(publicKey: Data(repeating: 0, count: 63)) == nil)
    }
}

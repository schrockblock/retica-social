import Foundation
import Testing
@testable import SocialKernel

@Suite struct GroupLinkTests {
    let owner = Signer.ephemeral()
    let member = Signer.ephemeral()

    func link(_ name: String = "Town square") throws -> GroupLink {
        let (id, nonce) = CircleID.mint(owner: owner.identity)
        let via = try #require(ContactID(publicKey: member.publicKey))
        return GroupLink(pointer: GroupPointer(circle: id, owner: owner.identity, nonce: nonce, name: name), via: via)
    }

    @Test func roundTrips() throws {
        let original = try link()
        #expect(original.uri.hasPrefix("lxma://group?"))
        #expect(GroupLink.parse(original.uri) == original)
        // Surrounding whitespace and an upper-case scheme still parse, as a contact code's do.
        #expect(GroupLink.parse("  \n" + original.uri + " ") == original)
        let shouted = "LXMA://GROUP?" + original.uri.dropFirst("lxma://group?".count)
        #expect(GroupLink.parse(shouted) == original)
    }

    @Test func aMismatchedIdDoesNotParse() throws {
        var forged = try link()
        forged.pointer.circle = CircleID.random()
        #expect(!forged.pointer.isValid)
        #expect(GroupLink.parse(forged.uri) == nil)
        var otherOwner = try link()
        otherOwner.pointer.owner = member.identity
        #expect(GroupLink.parse(otherOwner.uri) == nil)
    }

    @Test func aBlankNameOrAMissingFieldDoesNotParse() throws {
        #expect(GroupLink.parse(try link("   ").uri) == nil)
        let uri = try link().uri
        for field in ["c=", "o=", "n=", "v=", "name="] {
            let without = uri.split(separator: "&").filter { !$0.hasPrefix(field) && !$0.contains("?" + field) }
            #expect(GroupLink.parse(without.joined(separator: "&")) == nil, "without \(field)")
        }
        // A bad key for `via`.
        let badKey = uri.replacingOccurrences(of: "&v=", with: "&v=00")
        #expect(GroupLink.parse(badKey) == nil)
    }

    @Test func aContactCodeIsNotAGroupLink() throws {
        let contact = try #require(ContactID(publicKey: member.publicKey))
        #expect(GroupLink.parse(contact.uri) == nil)
        // And the reverse: a group link is never a contact code.
        let group = try link()
        #expect(ContactID(uri: group.uri) == nil)
        if case .success = ContactID.parse(group.uri) { Issue.record("a group link parsed as a contact") }
    }

    @Test func aNameWithSpacesAndEmojiRoundTrips() throws {
        let names = ["Hill Street Allotments", "Café & Co. 🌻🌻", "a=b&c?d#e/f%20g", "日本語のグループ"]
        for name in names {
            let original = try link(name)
            #expect(!original.uri.contains(" "))
            let parsed = try #require(GroupLink.parse(original.uri))
            #expect(parsed.pointer.name == name)
            #expect(parsed == original)
        }
    }
}

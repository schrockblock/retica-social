import Foundation
import Testing
@testable import SocialKernel

@Suite struct PeopleTests {
    let ada = Signer.ephemeral()
    let bob = Signer.ephemeral()

    func profile(_ signer: Signer, _ name: String, at: UInt64, scope: Scope? = nil, kind: RecordKind = .profile) throws -> RecordEnvelope {
        try #require(RecordEnvelope(signer.sign(
            ProfileBody(displayName: name), kind: kind, scope: scope ?? .publicLog(signer.identity), issuedAt: at)))
    }

    @Test func unknownPersonFallsBackToShortID() {
        let people = People()
        #expect(people.name(of: ada.identity) == String(ada.identity.hex.prefix(8)))
        #expect(people.name(of: ada.identity).count == 8)
        #expect(people.profile(of: ada.identity) == nil)
    }

    @Test func latestProfileWinsInAnyOrder() throws {
        let old = try profile(ada, "Ada L", at: 1)
        let new = try profile(ada, "Ada Lovelace", at: 2)
        let bobs = try profile(bob, "Bob", at: 1)
        #expect(People.rebuild(from: [old, new, bobs]).name(of: ada.identity) == "Ada Lovelace")
        #expect(People.rebuild(from: [new, old, bobs]).name(of: ada.identity) == "Ada Lovelace")
        #expect(People.rebuild(from: [new, old, bobs]).name(of: bob.identity) == "Bob")

        var people = People.rebuild(from: [new])
        people.add([old])
        #expect(people.name(of: ada.identity) == "Ada Lovelace")
        #expect(people.profile(of: ada.identity)?.displayName == "Ada Lovelace")
    }

    @Test func profileOutsideTheAuthorsPublicLogIsIgnored() throws {
        let inCircle = try profile(ada, "Circle Ada", at: 5, scope: .circle(FriendsCircle.id(of: ada.identity)))
        let inBobsLog = try profile(ada, "Squatter", at: 6, scope: .publicLog(bob.identity))
        let people = People.rebuild(from: [inCircle, inBobsLog])
        #expect(people.name(of: ada.identity) == String(ada.identity.hex.prefix(8)))
        #expect(people.name(of: bob.identity) == String(bob.identity.hex.prefix(8)))
    }

    @Test func recordOfAnotherKindIsIgnored() throws {
        let post = try profile(ada, "Not a profile", at: 9, kind: .post)
        let real = try profile(ada, "Ada", at: 1)
        #expect(People.rebuild(from: [real, post]).name(of: ada.identity) == "Ada")
        #expect(People.rebuild(from: [post]).profile(of: ada.identity) == nil)
    }

    @Test func invalidNameFallsBackToShortID() throws {
        let blank = try profile(ada, "   ", at: 1)
        #expect(People.rebuild(from: [blank]).name(of: ada.identity) == String(ada.identity.hex.prefix(8)))
        let padded = try profile(bob, "  Bob  ", at: 1)
        #expect(People.rebuild(from: [padded]).name(of: bob.identity) == "Bob")
    }
}

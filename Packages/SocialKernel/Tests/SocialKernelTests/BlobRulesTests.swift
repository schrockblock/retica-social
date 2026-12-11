import Foundation
import Testing
@testable import SocialKernel

/// Whom a phone asks for a blob, and what it drops when the cache is over budget.
@Suite struct BlobRulesTests {
    let limits = MediaLimits.standard
    let blob: BlobID = Data(repeating: 0xB1, count: 32)

    /// A scope of `count` readers: me, the author and the source are its first three.
    func scope(_ count: Int) -> (readers: Set<IdentityHash>, me: IdentityHash, author: IdentityHash, source: IdentityHash) {
        let members = spreadMembers(count)
        return (Set(members), members[0], members[1], members[2])
    }

    func ask(_ s: (readers: Set<IdentityHash>, me: IdentityHash, author: IdentityHash, source: IdentityHash),
             blob: BlobID? = nil, source: IdentityHash?? = nil, me: IdentityHash? = nil,
             blocked: Set<IdentityHash> = [], limits: MediaLimits? = nil) -> [IdentityHash] {
        BlobRules.candidates(blob: blob ?? self.blob, source: source ?? s.source, author: s.author,
                             readers: s.readers, me: me ?? s.me, blocked: blocked,
                             limits: limits ?? self.limits)
    }

    @Test func sourceThenOthersThenAuthorInALargeScope() {
        let s = scope(200)
        let order = ask(s)
        #expect(order.count == 8)
        #expect(order.first == s.source)
        #expect(order.last == s.author)
        let others = order.dropFirst().dropLast()
        #expect(others.count == 6)
        #expect(Set(others).count == 6)
        #expect(others.allSatisfy { s.readers.contains($0) && ![s.me, s.author, s.source].contains($0) })
    }

    @Test func authorFirstAtSixtyFour() {
        let s = scope(64)
        let order = ask(s)
        #expect(order.count == 8)
        #expect(order[0] == s.author)
        #expect(order[1] == s.source)
        #expect(order.dropFirst(2).allSatisfy { s.readers.contains($0) && ![s.me, s.author, s.source].contains($0) })
    }

    @Test func sourceFirstAtSixtyFive() {
        let s = scope(65)
        let order = ask(s)
        #expect(order.count == 8)
        #expect(order.first == s.source)
        #expect(order.last == s.author)
        // The threshold is the limit's, not a constant.
        var small = limits
        small.authorFirstUpTo = 4
        #expect(ask(scope(4), limits: small).first == scope(4).author)
        #expect(ask(scope(5), limits: small).first == scope(5).source)
    }

    @Test func atMostSixOthers() {
        #expect(ask(scope(10_000)).count == 8)
        #expect(ask(scope(64)).count == 8)
        // Exactly six others to choose from, then seven.
        #expect(ask(scope(9)).count == 8)
        #expect(ask(scope(10)).count == 8)
        // Fewer readers than that: everyone, once.
        let five = scope(5)
        #expect(Set(ask(five)) == five.readers.subtracting([five.me]))
        #expect(ask(five).count == 4)
        var two = limits
        two.otherCandidates = 2
        #expect(ask(scope(200), limits: two).count == 4)
        two.otherCandidates = 0
        let none = scope(200)
        #expect(ask(none, limits: two) == [none.source, none.author])
    }

    @Test func blockedAndMeAreSkipped() {
        for size in [20, 200] {
            let s = scope(size)
            let plain = ask(s)
            #expect(!plain.contains(s.me))

            let noSource = ask(s, blocked: [s.source])
            #expect(!noSource.contains(s.source))
            #expect(noSource.contains(s.author))
            #expect(noSource.count == 7)

            let noAuthor = ask(s, blocked: [s.author])
            #expect(!noAuthor.contains(s.author))
            #expect(noAuthor.count == 7)

            // Blocking the others it would have asked brings in different ones.
            let others = Set(plain).subtracting([s.source, s.author])
            let replaced = ask(s, blocked: others)
            #expect(Set(replaced).isDisjoint(with: others))
            #expect(replaced.count == 8)

            // The author sent it: asked once. I am the source (my own post, relaunched): not asked.
            let fromAuthor = ask(s, source: .some(s.author))
            #expect(fromAuthor.filter { $0 == s.author }.count == 1)
            #expect(fromAuthor.count == 7)
            #expect(!ask(s, source: .some(s.me)).contains(s.me))
            #expect(ask(s, source: .some(nil)).count == 7)
        }
        // A source who is not a reader of the scope is still asked.
        let s = scope(200)
        let stranger = spreadMembers(1, salt: 0x77)[0]
        #expect(ask(s, source: .some(stranger)).first == stranger)
    }

    @Test func differentPhonesGetDifferentOrders() {
        let s = scope(200)
        let members = spreadMembers(200)
        func others(_ order: [IdentityHash]) -> [IdentityHash] { Array(order.dropFirst().dropLast()) }
        let mine = others(ask(s))
        #expect(others(ask(s)) == mine)
        var distinct: Set<[IdentityHash]> = [mine]
        for phone in members[3..<13] {
            distinct.insert(others(ask(s, me: phone)))
        }
        #expect(distinct.count == 11)
        // And one phone asks different people for different blobs.
        #expect(others(ask(s, blob: Data(repeating: 0xB2, count: 32))) != mine)
    }

    // MARK: Eviction

    let ada = spreadMembers(3, salt: 0x11)[0]
    let bea = spreadMembers(3, salt: 0x11)[1]

    func row(_ seed: UInt8, _ size: Int, _ tier: String, shown: UInt64 = 0, mine: Bool = false,
             author: IdentityHash? = nil) -> BlobRow {
        BlobRow(id: Data(repeating: seed, count: 32), size: size, tier: tier, mine: mine,
                author: author ?? ada, lastShown: shown)
    }

    func ids(_ seeds: UInt8...) -> [BlobID] { seeds.map { Data(repeating: $0, count: 32) } }

    @Test func evictsFullBeforeScreenBeforeThumb() {
        // Shown in the order thumb, screen, full, so recency alone would drop the thumbs first.
        let rows = [
            row(1, 100, "thumb", shown: 10), row(2, 100, "thumb", shown: 20),
            row(3, 100, "screen", shown: 30), row(4, 100, "screen", shown: 40),
            row(5, 100, "full", shown: 60), row(6, 100, "full", shown: 50),
        ]
        // Least recently shown first within a tier.
        #expect(BlobRules.evictions(rows, blockedAuthors: [], budget: 500) == ids(6))
        #expect(BlobRules.evictions(rows, blockedAuthors: [], budget: 400) == ids(6, 5))
        #expect(BlobRules.evictions(rows, blockedAuthors: [], budget: 300) == ids(6, 5, 3))
        #expect(BlobRules.evictions(rows, blockedAuthors: [], budget: 150) == ids(6, 5, 3, 4, 1))
        #expect(BlobRules.evictions(rows, blockedAuthors: [], budget: 0) == ids(6, 5, 3, 4, 1, 2))
        #expect(BlobRules.evictions(rows.reversed(), blockedAuthors: [], budget: 150) == ids(6, 5, 3, 4, 1))
        // A tier this version does not know goes with the largest.
        let later = rows + [row(7, 100, "original", shown: 99)]
        #expect(BlobRules.evictions(later, blockedAuthors: [], budget: 500) == ids(6, 5))
    }

    @Test func neverEvictsMine() {
        let rows = [
            row(1, 1_000, "full", shown: 1, mine: true),
            row(2, 100, "full", shown: 2),
            row(3, 100, "thumb", shown: 3),
            row(4, 1_000, "screen", shown: 4, mine: true),
        ]
        // Mine do not count against the budget either: 200 bytes of other people's fit 200.
        #expect(BlobRules.evictions(rows, blockedAuthors: [], budget: 200).isEmpty)
        #expect(BlobRules.evictions(rows, blockedAuthors: [], budget: 199) == ids(2))
        #expect(BlobRules.evictions(rows, blockedAuthors: [], budget: 0) == ids(2, 3))
        // Not even when I am somehow on my own block list.
        #expect(BlobRules.evictions(rows, blockedAuthors: [ada], budget: 0) == ids(2, 3))
    }

    @Test func blockedAuthorsGoFirst() {
        let rows = [
            row(1, 100, "full", shown: 1),
            row(2, 100, "thumb", shown: 90, author: bea),
            row(3, 100, "screen", shown: 80, author: bea),
            row(4, 100, "full", shown: 2),
        ]
        #expect(BlobRules.evictions(rows, blockedAuthors: [bea], budget: 300) == ids(3))
        #expect(BlobRules.evictions(rows, blockedAuthors: [bea], budget: 200) == ids(3, 2))
        #expect(BlobRules.evictions(rows, blockedAuthors: [bea], budget: 100) == ids(3, 2, 1))
        // Nothing of theirs goes while the cache fits.
        #expect(BlobRules.evictions(rows, blockedAuthors: [bea], budget: 400).isEmpty)
        // Unblocked, they are treated as anyone.
        #expect(BlobRules.evictions(rows, blockedAuthors: [], budget: 300) == ids(1))
    }

    @Test func underBudgetEvictsNothing() {
        let rows = [row(1, 100, "full"), row(2, 100, "screen"), row(3, 100, "thumb")]
        #expect(BlobRules.evictions(rows, blockedAuthors: [], budget: 500_000_000).isEmpty)
        #expect(BlobRules.evictions(rows, blockedAuthors: [], budget: 301).isEmpty)
        #expect(BlobRules.evictions([], blockedAuthors: [], budget: 0).isEmpty)
    }

    @Test func exactlyAtBudgetEvictsNothing() {
        let rows = [row(1, 100, "full"), row(2, 100, "screen"), row(3, 100, "thumb")]
        #expect(BlobRules.evictions(rows, blockedAuthors: [], budget: 300).isEmpty)
    }

    @Test func oneByteOverEvictsOne() {
        let rows = [row(1, 100, "full"), row(2, 100, "screen"), row(3, 100, "thumb")]
        #expect(BlobRules.evictions(rows, blockedAuthors: [], budget: 299) == ids(1))
        // Evicting stops at the budget, not one blob past it.
        #expect(BlobRules.evictions(rows, blockedAuthors: [], budget: 200) == ids(1))
        #expect(BlobRules.evictions(rows, blockedAuthors: [], budget: 199) == ids(1, 2))
    }
}

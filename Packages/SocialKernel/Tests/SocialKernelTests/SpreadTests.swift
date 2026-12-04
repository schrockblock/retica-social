import Foundation
import CryptoKit
import Testing
@testable import SocialKernel

/// `n` distinct members, deterministic.
func spreadMembers(_ n: Int, salt: UInt8 = 0xAB) -> [IdentityHash] {
    (0..<n).map { i in
        IdentityHash(unchecked: Data([salt, UInt8((i >> 16) & 0xFF), UInt8((i >> 8) & 0xFF), UInt8(i & 0xFF)]
                                     + Array(repeating: 0x5A, count: 12)))
    }
}

func spreadRecord(_ i: Int) -> RecordID {
    RecordID(unchecked: Data((0..<32).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ i) }))
}

@Suite struct SpreadTests {
    let limits = SpreadLimits.standard

    @Test func forwardCountsAtEveryThreshold() {
        #expect(limits.forward(knownMembers: 65) == 3)
        #expect(limits.forward(knownMembers: 299) == 3)
        #expect(limits.forward(knownMembers: 300) == 2)
        #expect(limits.forward(knownMembers: 1_000) == 2)
        #expect(limits.forward(knownMembers: 1_001) == 1)
        #expect(limits.forward(knownMembers: 100_000) == 1)
    }

    @Test func theStandardNumbersAreThePlans() {
        #expect(limits.largeAbove == 64)
        #expect(limits.maxSeeds == 32)
        #expect(limits.membershipSeeds == 8)
        #expect(limits.governanceForward == 3)
        #expect(limits.forwardMaxAgeMilliseconds == 86_400_000)
        #expect(limits.forwardsPerAuthorPerHour == 20)
        #expect(limits.digestAbove == 256)
        #expect(limits.memberPage == 500)
        #expect(limits.reconcileInterval == .seconds(300))
        #expect(limits.reconcilePeers == 3)
    }

    @Test func classifiesEveryKind() {
        #expect(Spread.classify(.roster) == .governance)
        #expect(Spread.classify(.ban) == .governance)
        #expect(Spread.classify(.join) == .membership)
        #expect(Spread.classify(.leave) == .membership)
        for kind in RecordKind.allCases where ![.roster, .ban, .join, .leave].contains(kind) {
            #expect(Spread.classify(kind) == .content, "\(kind)")
        }
    }

    @Test func atSixtyFourEveryoneIsASeed() {
        let people = spreadMembers(64)
        let seeds = Spread.seeds(record: spreadRecord(1), kind: .post, participants: Set(people), interested: [],
                                 me: people[0], limits: limits)
        #expect(seeds.count == 63)
        #expect(seeds == people.dropFirst().sorted())
        #expect(!Spread.isLarge(64, limits: limits))
    }

    @Test func atSixtyFiveSeedsAreCapped() {
        let people = spreadMembers(65)
        let seeds = Spread.seeds(record: spreadRecord(1), kind: .post, participants: Set(people), interested: [],
                                 me: people[0], limits: limits)
        #expect(seeds.count == 32)
        #expect(Set(seeds).count == 32)
        #expect(Set(seeds).isSubset(of: Set(people)))
        #expect(Spread.isLarge(65, limits: limits))
    }

    @Test func interestedComeFirstAndAreCapped() {
        let people = spreadMembers(500)
        let interested = Array(people[100..<140])
        let seeds = Spread.seeds(record: spreadRecord(2), kind: .comment, participants: Set(people),
                                 interested: interested, me: people[0], limits: limits)
        #expect(seeds == Array(interested.prefix(32)))
    }

    @Test func interestedOutsideTheGroupAreIgnored() {
        let people = spreadMembers(200)
        let outsiders = spreadMembers(5, salt: 0x01)
        let friend = people[7]
        let seeds = Spread.seeds(record: spreadRecord(3), kind: .post, participants: Set(people),
                                 interested: outsiders + [friend, friend], me: people[0], limits: limits)
        #expect(seeds.first == friend)
        #expect(seeds.count == 32)
        #expect(Set(seeds).isDisjoint(with: outsiders))
        #expect(Set(seeds).count == 32)
    }

    @Test func seedsNeverIncludeMe() {
        let people = spreadMembers(300)
        let me = people[42]
        for i in 0..<20 {
            let seeds = Spread.seeds(record: spreadRecord(i), kind: .post, participants: Set(people),
                                     interested: [me], me: me, limits: limits)
            #expect(!seeds.contains(me))
            #expect(seeds.count == 32)
        }
        let small = Spread.seeds(record: spreadRecord(0), kind: .post, participants: Set(people.prefix(10)),
                                 interested: [], me: people[3], limits: limits)
        #expect(!small.contains(people[3]))
    }

    @Test func seedsAreTheSameOnEveryCall() {
        let people = spreadMembers(400)
        let one = Spread.seeds(record: spreadRecord(4), kind: .post, participants: Set(people), interested: [],
                               me: people[0], limits: limits)
        // A set built in another order.
        let two = Spread.seeds(record: spreadRecord(4), kind: .post, participants: Set(people.reversed()),
                               interested: [], me: people[0], limits: limits)
        #expect(one == two)
    }

    @Test func seedsDifferBetweenRecords() {
        let people = spreadMembers(400)
        let one = Spread.seeds(record: spreadRecord(5), kind: .post, participants: Set(people), interested: [],
                               me: people[0], limits: limits)
        let two = Spread.seeds(record: spreadRecord(6), kind: .post, participants: Set(people), interested: [],
                               me: people[0], limits: limits)
        #expect(Set(one) != Set(two))
    }

    @Test func membershipRecordsGetEightSeedsAndNoForward() {
        let people = spreadMembers(500)
        for kind in [RecordKind.join, .leave] {
            let seeds = Spread.seeds(record: spreadRecord(7), kind: kind, participants: Set(people), interested: [],
                                     me: people[0], limits: limits)
            #expect(seeds.count == 8)
            let forwards = Spread.forwardTargets(record: spreadRecord(7), kind: kind, participants: Set(people),
                                                 me: people[1], excluding: [], limits: limits)
            #expect(forwards.isEmpty)
        }
    }

    @Test func governanceForwardsThreeEvenAboveAThousand() {
        let people = spreadMembers(1_500)
        for kind in [RecordKind.roster, .ban] {
            let forwards = Spread.forwardTargets(record: spreadRecord(8), kind: kind, participants: Set(people),
                                                 me: people[1], excluding: [], limits: limits)
            #expect(forwards.count == 3)
        }
        let content = Spread.forwardTargets(record: spreadRecord(8), kind: .post, participants: Set(people),
                                            me: people[1], excluding: [], limits: limits)
        #expect(content.count == 1)
        let seeds = Spread.seeds(record: spreadRecord(8), kind: .ban, participants: Set(people), interested: [],
                                 me: people[0], limits: limits)
        #expect(seeds.count == 32)
    }

    @Test func twoForwardersPickDifferentTargets() {
        let people = spreadMembers(500)
        let a = Spread.forwardTargets(record: spreadRecord(9), kind: .post, participants: Set(people),
                                      me: people[1], excluding: [], limits: limits)
        let b = Spread.forwardTargets(record: spreadRecord(9), kind: .post, participants: Set(people),
                                      me: people[2], excluding: [], limits: limits)
        #expect(a.count == 2)
        #expect(b.count == 2)
        #expect(Set(a) != Set(b))
    }

    @Test func forwardSkipsExcludedAndMe() {
        let people = spreadMembers(200)
        let me = people[1]
        let first = Spread.forwardTargets(record: spreadRecord(10), kind: .post, participants: Set(people),
                                          me: me, excluding: [], limits: limits)
        #expect(first.count == 3)
        #expect(!first.contains(me))
        let excluded = Set(first.prefix(2))
        let second = Spread.forwardTargets(record: spreadRecord(10), kind: .post, participants: Set(people),
                                           me: me, excluding: excluded, limits: limits)
        #expect(second.count == 3)
        #expect(second.first == first[2])
        #expect(Set(second).isDisjoint(with: excluded))
        #expect(!second.contains(me))
    }

    @Test func smallCirclesNeverForward() {
        for size in [2, 30, 64] {
            let people = spreadMembers(size)
            for kind in [RecordKind.post, .roster, .ban] {
                let forwards = Spread.forwardTargets(record: spreadRecord(11), kind: kind, participants: Set(people),
                                                     me: people[1], excluding: [], limits: limits)
                #expect(forwards.isEmpty)
            }
        }
        let large = spreadMembers(65)
        #expect(!Spread.forwardTargets(record: spreadRecord(11), kind: .post, participants: Set(large),
                                       me: large[1], excluding: [], limits: limits).isEmpty)
    }

    /// The orders the plan names, checked against CryptoKit: seeds by `SHA256(record ‖ member)`,
    /// forwards by `SHA256(record ‖ me ‖ member)`, ascending.
    @Test func ordersAreAscendingSHA256() {
        let people = spreadMembers(300)
        let record = spreadRecord(13)
        let me = people[0]
        func digest(_ parts: [Data]) -> [UInt8] { Array(SHA256.hash(data: parts.reduce(Data(), +))) }
        let seedOrder = people.dropFirst().sorted {
            digest([record.bytes, $0.bytes]).lexicographicallyPrecedes(digest([record.bytes, $1.bytes]))
        }
        #expect(Spread.seeds(record: record, kind: .post, participants: Set(people), interested: [], me: me,
                             limits: limits) == Array(seedOrder.prefix(32)))
        let forwarder = people[5]
        let forwardOrder = people.filter { $0 != forwarder }.sorted {
            digest([record.bytes, forwarder.bytes, $0.bytes])
                .lexicographicallyPrecedes(digest([record.bytes, forwarder.bytes, $1.bytes]))
        }
        #expect(Spread.forwardTargets(record: record, kind: .post, participants: Set(people), me: forwarder,
                                      excluding: [], limits: limits) == Array(forwardOrder.prefix(2)))
    }

    @Test func shrunkLimitsAreHonoured() {
        var small = SpreadLimits()
        small.largeAbove = 4
        small.maxSeeds = 2
        small.membershipSeeds = 2
        small.forwardSmall = 1
        let people = spreadMembers(5)
        #expect(Spread.seeds(record: spreadRecord(12), kind: .post, participants: Set(people.prefix(4)),
                             interested: [], me: people[0], limits: small).count == 3)
        #expect(Spread.seeds(record: spreadRecord(12), kind: .post, participants: Set(people),
                             interested: [], me: people[0], limits: small).count == 2)
        #expect(Spread.forwardTargets(record: spreadRecord(12), kind: .post, participants: Set(people),
                                      me: people[1], excluding: [], limits: small).count == 1)
    }
}

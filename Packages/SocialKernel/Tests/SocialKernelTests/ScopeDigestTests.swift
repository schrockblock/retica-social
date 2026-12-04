import Foundation
import Testing
@testable import SocialKernel

@Suite struct ScopeDigestTests {
    static let day: UInt64 = ScopeDigest.millisecondsPerDay

    func stamp(_ seed: UInt8, at issuedAt: UInt64, kind: RecordKind = .post) -> RecordStamp {
        var bytes = Data(repeating: 0, count: RecordID.length)
        bytes[0] = seed
        bytes[7] = seed &* 31
        bytes[8] = 0xFF   // beyond the first 8 bytes: must not matter
        return RecordStamp(id: RecordID(unchecked: bytes), issuedAt: issuedAt, kind: kind)
    }

    @Test func sameIdsInAnyOrderGiveTheSameDigest() {
        let stamps = (1...9).map { stamp(UInt8($0), at: Self.day * UInt64(20_000 + $0 % 3) + UInt64($0)) }
        let digest = ScopeDigest.days(stamps)
        #expect(digest.count == 3)
        #expect(ScopeDigest.days(stamps.reversed()) == digest)
        #expect(ScopeDigest.days(stamps.shuffled()) == digest)
        #expect(digest.map(\.day) == [20_000, 20_001, 20_002])
        #expect(digest.allSatisfy { $0.xor.count == 8 })
        #expect(ScopeDigest.governance(stamps.map(\.id)) == ScopeDigest.governance(stamps.reversed().map(\.id)))
        #expect(ScopeDigest.governance(stamps.map(\.id)).count == 8)
    }

    @Test func oneMissingIdChangesOnlyItsDay() {
        let stamps = (1...9).map { stamp(UInt8($0), at: Self.day * UInt64(20_000 + $0 % 3) + UInt64($0)) }
        let full = ScopeDigest.days(stamps)
        // Each id in turn, the first and the last included.
        for removed in stamps {
            let missing = stamps.filter { $0.id != removed.id }
            let partial = ScopeDigest.days(missing)
            #expect(partial.count == 3)
            let changed = zip(full, partial).filter { $0.0 != $0.1 }.map(\.0.day)
            #expect(changed == [ScopeDigest.day(of: removed.issuedAt)])
            #expect(ScopeDigest.governance(missing.map(\.id)) != ScopeDigest.governance(stamps.map(\.id)))
        }
    }

    @Test func midnightUTCSplitsDays() {
        let midnight = Self.day * 20_500
        #expect(ScopeDigest.day(of: midnight - 1) == 20_499)
        #expect(ScopeDigest.day(of: midnight) == 20_500)
        let digest = ScopeDigest.days([stamp(1, at: midnight - 1), stamp(2, at: midnight)])
        #expect(digest.map(\.day) == [20_499, 20_500])
    }

    @Test func emptyScopeGivesNoDays() {
        #expect(ScopeDigest.days([]).isEmpty)
        #expect(ScopeDigest.governance([]) == Data(count: 8))
    }
}

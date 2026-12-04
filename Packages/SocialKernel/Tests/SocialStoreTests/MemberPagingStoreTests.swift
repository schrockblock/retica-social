import Foundation
import Testing
import SQLiteData
import SocialKernel
@testable import SocialStore

/// The `member_paging` table behind `MemberPagingStore.live(db:)`, across a relaunch (the database
/// file opened again).
@Suite struct MemberPagingStoreTests {
    let path = FileManager.default.temporaryDirectory
        .appendingPathComponent("member-paging-\(UUID().uuidString).sqlite").path
    let circle = CircleID(unchecked: Data(repeating: 0xC1, count: CircleID.length))
    let other = CircleID(unchecked: Data(repeating: 0xC2, count: CircleID.length))
    let ada = IdentityHash(unchecked: Data(repeating: 0xAD, count: IdentityHash.length))
    let bea = IdentityHash(unchecked: Data(repeating: 0xBE, count: IdentityHash.length))

    @Test func savesAndResumes() async throws {
        defer { try? FileManager.default.removeItem(atPath: path) }
        let first = MemberPagingStore.live(db: try openDatabase(atPath: path))
        #expect(try await first.cursor(circle) == nil)
        try await first.save(circle, nil, false)
        try await first.save(other, nil, false)
        try await first.save(circle, ada, false)

        let relaunched = MemberPagingStore.live(db: try openDatabase(atPath: path))
        let saved = try #require(try await relaunched.cursor(circle))
        #expect(saved.after == ada)
        #expect(saved.done == false)
        #expect(try await relaunched.unfinished() == [circle, other].sorted())
        try await relaunched.save(circle, bea, false)
        #expect(try await relaunched.cursor(circle)?.after == bea)
    }

    @Test func doneIsRemembered() async throws {
        defer { try? FileManager.default.removeItem(atPath: path) }
        let first = MemberPagingStore.live(db: try openDatabase(atPath: path))
        try await first.save(circle, ada, true)
        try await first.save(other, nil, false)

        let relaunched = MemberPagingStore.live(db: try openDatabase(atPath: path))
        let saved = try #require(try await relaunched.cursor(circle))
        #expect(saved.done)
        #expect(saved.after == ada)
        #expect(try await relaunched.unfinished() == [other])
    }
}

/// `RecordStore.stamps`: what a digest needs, in issue order, from a cutoff.
@Suite struct RecordStoreStampsTests {
    @Test func stampsListIdTimeAndKindFromTheCutoffInIssueOrder() async throws {
        let store = try RecordStore.inMemory()
        let signer = Signer.ephemeral()
        let circle = CircleID(unchecked: Data(repeating: 0xC1, count: CircleID.length))
        func record(_ kind: RecordKind, _ at: UInt64, scope: SocialKernel.Scope? = nil) throws -> RecordEnvelope {
            try #require(RecordEnvelope(try signer.sign(PostBody(text: "\(at)"), kind: kind,
                                                        scope: scope ?? .circle(circle), issuedAt: at)))
        }
        let old = try record(.post, 100)
        let ban = try record(.ban, 300)
        let post = try record(.post, 200)
        let elsewhere = try record(.post, 250, scope: .publicLog(signer.identity))
        for item in [old, ban, post, elsewhere] { _ = try await store.append(item, 1) }

        #expect(try await store.stamps(.circle(circle), 200) == [
            RecordStamp(id: post.id, issuedAt: 200, kind: .post),
            RecordStamp(id: ban.id, issuedAt: 300, kind: .ban),
        ])
        #expect(try await store.stamps(.circle(circle), 0).map(\.id) == [old.id, post.id, ban.id])
    }
}

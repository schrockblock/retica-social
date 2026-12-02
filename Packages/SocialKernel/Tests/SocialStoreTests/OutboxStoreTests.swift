import Foundation
import Testing
import SQLiteData
import SocialKernel
@testable import SocialStore

/// The `outbox` table behind `OutboxStore.live(db:)`.
@Suite struct OutboxStoreTests {
    let db: any DatabaseWriter
    let store: OutboxStore
    let bob = IdentityHash(unchecked: Data(repeating: 0xB0, count: IdentityHash.length))
    let cal = IdentityHash(unchecked: Data(repeating: 0xCA, count: IdentityHash.length))
    let one = RecordID(unchecked: Data(repeating: 1, count: RecordID.length))
    let two = RecordID(unchecked: Data(repeating: 2, count: RecordID.length))

    init() throws {
        db = try openDatabase(atPath: "")
        store = .live(db: db)
    }

    @Test func enqueueWritesOneUntriedRowPerRecipientAndKeepsARowAlreadyHeld() async throws {
        try await store.enqueue(one, [bob, cal], 100)
        try await store.markTried(one, [bob], 150)
        try await store.enqueue(one, [bob], 200)
        #expect(try await store.rows() == [
            OutboxRow(record: one, recipient: bob, createdAt: 100, attempts: 1, lastTriedAt: 150),
            OutboxRow(record: one, recipient: cal, createdAt: 100),
        ])
    }

    @Test func markTriedCountsEachTryForTheNamedRecipientsOnly() async throws {
        try await store.enqueue(one, [bob, cal], 100)
        try await store.markTried(one, [bob], 110)
        try await store.markTried(one, [bob], 220)
        let rows = try await store.rows()
        #expect(rows.first { $0.recipient == bob } == OutboxRow(record: one, recipient: bob, createdAt: 100, attempts: 2, lastTriedAt: 220))
        #expect(rows.first { $0.recipient == cal } == OutboxRow(record: one, recipient: cal, createdAt: 100))
    }

    @Test func settleEndsOnlyThatRecipientsRowsForThoseRecords() async throws {
        try await store.enqueue(one, [bob, cal], 100)
        try await store.enqueue(two, [bob], 101)
        try await store.settle([one, two], bob)
        #expect(try await store.rows() == [OutboxRow(record: one, recipient: cal, createdAt: 100)])
    }

    @Test func expireEndsRowsCreatedBeforeTheCutoffOnly() async throws {
        try await store.enqueue(one, [bob], 100)
        try await store.enqueue(two, [bob], 200)
        try await store.expire(200)
        #expect(try await store.rows().map(\.record) == [two])
    }

    @Test func rowsSurviveANewStoreOverTheSameDatabase() async throws {
        try await store.enqueue(one, [bob], 100)
        let relaunched = OutboxStore.live(db: db)
        #expect(try await relaunched.rows() == [OutboxRow(record: one, recipient: bob, createdAt: 100)])
    }

    @Test func theDisabledStoreHoldsNothing() async throws {
        let disabled = OutboxStore.disabled
        try await disabled.enqueue(one, [bob], 100)
        #expect(try await disabled.rows().isEmpty)
    }
}

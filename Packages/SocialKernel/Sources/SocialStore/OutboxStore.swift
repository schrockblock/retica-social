import Foundation
import ComposableArchitecture
import SQLiteData
import SocialKernel

/// The durable outbox's rules. Times are milliseconds since 1970, as everywhere in the store.
///
/// A row is one (record, recipient) still owed. It ends at the first of: a delivery proof for its
/// packet, the recipient naming the record in a pull's `have` list or being served it, or its age
/// passing `expiry`. Rows are tried at launch, when the transport comes online, and when the
/// recipient becomes reachable; a try is counted only when a path to the recipient is known (a
/// packet actually goes on the air), never more often than `minRetryGap`, at most `maxAttempts`.
public enum Outbox {
    /// A row older than this is given up: the recipient can still pull the record from me or a
    /// co-member. 14 days, as Nbhd's TravelOutbox.
    public static let expiry: UInt64 = 14 * 24 * 60 * 60 * 1000
    /// A row is not resent within this long of its last try (the proof of the last try may still
    /// be on its way: ReTiCA waits 6 s + 6 s per hop for one, plus up to a 60 s sweep). Launch
    /// ignores it: nothing sent before a quit is still waiting in memory.
    public static let minRetryGap: UInt64 = 2 * 60 * 1000
    /// Packets one row may put on the air over its whole life.
    public static let maxAttempts = 8
    /// How long after a recipient becomes reachable its rows are retried: time for the proof of
    /// what the mesh held for it (sent as the path appeared) to come back, and for its own pull
    /// (whose `have` list settles rows) to reach me, so neither is answered with a second copy.
    public static let reachableSettleDelay: Duration = .seconds(10)
}

/// One (record, recipient) still owed.
public struct OutboxRow: Equatable, Hashable, Sendable {
    public var record: RecordID
    public var recipient: IdentityHash
    /// When it was published (ms).
    public var createdAt: UInt64
    /// Packets put on the air for it so far.
    public var attempts: Int
    /// When the last of those went (ms); 0 = never.
    public var lastTriedAt: UInt64

    public init(record: RecordID, recipient: IdentityHash, createdAt: UInt64, attempts: Int = 0, lastTriedAt: UInt64 = 0) {
        self.record = record
        self.recipient = recipient
        self.createdAt = createdAt
        self.attempts = attempts
        self.lastTriedAt = lastTriedAt
    }
}

/// The records I published that some recipient has not been shown to have yet (`outbox` table).
@DependencyClient
public struct OutboxStore: Sendable {
    /// One row per recipient, attempts 0. A row already held is left as it is.
    public var enqueue: @Sendable (_ record: RecordID, _ recipients: [IdentityHash], _ now: UInt64) async throws -> Void
    /// Every row, oldest first (ties by record, then recipient).
    public var rows: @Sendable () async throws -> [OutboxRow]
    /// A packet for each of these rows went on the air at `now`: attempts + 1, lastTriedAt = now.
    public var markTried: @Sendable (_ record: RecordID, _ recipients: [IdentityHash], _ now: UInt64) async throws -> Void
    /// `recipient` has these records: their rows end. Unknown pairs are ignored.
    public var settle: @Sendable (_ records: [RecordID], _ recipient: IdentityHash) async throws -> Void
    /// Rows created before `cutoff` end (expiry).
    public var expire: @Sendable (_ createdBefore: UInt64) async throws -> Void
}

extension OutboxStore {
    public static func live(db: any DatabaseWriter) -> OutboxStore {
        OutboxStore(
            enqueue: { record, recipients, now in
                try await db.write { handle in
                    for recipient in recipients {
                        try #sql("""
                            INSERT OR IGNORE INTO outbox(record, recipient, createdAt, attempts, lastTriedAt)
                            VALUES (\(record.bytes), \(recipient.bytes), \(Int64(bitPattern: now)), 0, 0)
                            """).execute(handle)
                    }
                }
            },
            rows: {
                let rows = try await db.read { handle in
                    try #sql("""
                        SELECT record, recipient, createdAt, attempts, lastTriedAt FROM outbox
                        ORDER BY createdAt, record, recipient
                        """, as: (Data, Data, Int64, Int64, Int64).self).fetchAll(handle)
                }
                return rows.compactMap { record, recipient, createdAt, attempts, lastTriedAt in
                    guard let record = RecordID(record), let recipient = IdentityHash(recipient) else { return nil }
                    return OutboxRow(record: record, recipient: recipient,
                                     createdAt: UInt64(bitPattern: createdAt), attempts: Int(attempts),
                                     lastTriedAt: UInt64(bitPattern: lastTriedAt))
                }
            },
            markTried: { record, recipients, now in
                try await db.write { handle in
                    for recipient in recipients {
                        try #sql("""
                            UPDATE outbox SET attempts = attempts + 1, lastTriedAt = \(Int64(bitPattern: now))
                            WHERE record = \(record.bytes) AND recipient = \(recipient.bytes)
                            """).execute(handle)
                    }
                }
            },
            settle: { records, recipient in
                guard !records.isEmpty else { return }
                try await db.write { handle in
                    for record in records {
                        try #sql("""
                            DELETE FROM outbox WHERE record = \(record.bytes) AND recipient = \(recipient.bytes)
                            """).execute(handle)
                    }
                }
            },
            expire: { cutoff in
                try await db.write { handle in
                    try #sql("DELETE FROM outbox WHERE createdAt < \(Int64(bitPattern: cutoff))").execute(handle)
                }
            }
        )
    }

    /// A live outbox over a fresh in-memory database (tests). Keep the value to keep its rows (a
    /// relaunch in a test reuses it).
    public static func inMemory() throws -> OutboxStore {
        .live(db: try openDatabase(atPath: ""))
    }

    /// Holds nothing: every publish is sent once and never retried (the behaviour before the outbox).
    public static let disabled = OutboxStore(
        enqueue: { _, _, _ in }, rows: { [] }, markTried: { _, _, _ in }, settle: { _, _ in }, expire: { _ in })
}

extension OutboxStore: DependencyKey {
    /// Unimplemented: the app installs `.live(db:)` next to `RecordStore.live(db:)`.
    public static let liveValue = OutboxStore()
    /// Disabled, so reducer tests that never asked for an outbox see what they saw before it.
    public static let testValue = OutboxStore.disabled
}

extension DependencyValues {
    public var outboxStore: OutboxStore {
        get { self[OutboxStore.self] }
        set { self[OutboxStore.self] = newValue }
    }
}

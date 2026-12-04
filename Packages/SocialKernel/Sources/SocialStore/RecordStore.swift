import Foundation
import ComposableArchitecture
import SQLiteData
import SocialKernel

/// Every signed record this device holds, verified on the way in. Rows are never edited; a record
/// is identified by its content address, so appending one already held changes nothing.
@DependencyClient
public struct RecordStore: Sendable {
    /// Stores the record. Returns false (and stores nothing) when a record with its id is already held.
    public var append: @Sendable (_ record: RecordEnvelope, _ receivedAt: UInt64) async throws -> Bool
    /// Every record in the scope, `issuedAt` ascending (ties by id).
    public var records: @Sendable (_ scope: SocialKernel.Scope) async throws -> [RecordEnvelope]
    /// Ids of the records in the scope issued at or after `since`.
    public var recordIDs: @Sendable (_ scope: SocialKernel.Scope, _ since: UInt64) async throws -> [RecordID]
    public var record: @Sendable (_ id: RecordID) async throws -> RecordEnvelope?
    /// Every record of these kinds, `issuedAt` ascending (ties by id). No kinds, no records.
    public var all: @Sendable (_ kinds: [RecordKind]) async throws -> [RecordEnvelope]
    public var isEmpty: @Sendable () async throws -> Bool
    /// Every record of these kinds with the moment this device stored it (milliseconds since
    /// 1970), `issuedAt` ascending (ties by id). No kinds, no records. For the launch load.
    public var allReceived: @Sendable (_ kinds: [RecordKind]) async throws -> [StoredRecord]
    /// Id, `issuedAt` and kind of every record in the scope issued at or after `since`, `issuedAt`
    /// ascending (ties by id): what a day digest needs, without reading the records.
    public var stamps: @Sendable (_ scope: SocialKernel.Scope, _ since: UInt64) async throws -> [RecordStamp]
}

/// A stored record and when this device received it.
public struct StoredRecord: Equatable, Sendable {
    public var envelope: RecordEnvelope
    /// Milliseconds since 1970.
    public var receivedAt: UInt64

    public init(_ envelope: RecordEnvelope, receivedAt: UInt64) {
        self.envelope = envelope
        self.receivedAt = receivedAt
    }
}

extension RecordStore {
    public static func live(db: any DatabaseWriter) -> RecordStore {
        RecordStore(
            append: { record, receivedAt in
                try await db.write { handle in
                    try #sql("""
                        INSERT OR IGNORE INTO records(id, scope, kind, author, issuedAt, receivedAt, bytes)
                        VALUES (\(record.id.bytes), \(bind: record.scope.wire), \(bind: record.kind.rawValue),
                                \(record.author.bytes), \(Int64(bitPattern: record.issuedAt)),
                                \(Int64(bitPattern: receivedAt)), \(record.bytes))
                        """).execute(handle)
                    return handle.changesCount > 0
                }
            },
            records: { scope in
                let rows = try await db.read { handle in
                    try #sql("""
                        SELECT bytes FROM records WHERE scope = \(bind: scope.wire) ORDER BY issuedAt, id
                        """, as: Data.self).fetchAll(handle)
                }
                return rows.compactMap(RecordEnvelope.init(storedBytes:))
            },
            recordIDs: { scope, since in
                let rows = try await db.read { handle in
                    try #sql("""
                        SELECT id FROM records
                        WHERE scope = \(bind: scope.wire) AND issuedAt >= \(Int64(bitPattern: since))
                        ORDER BY issuedAt, id
                        """, as: Data.self).fetchAll(handle)
                }
                return rows.compactMap { RecordID($0) }
            },
            record: { id in
                let bytes = try await db.read { handle in
                    try #sql("SELECT bytes FROM records WHERE id = \(id.bytes)", as: Data.self).fetchOne(handle)
                }
                return bytes.flatMap(RecordEnvelope.init(storedBytes:))
            },
            all: { kinds in
                let rows = try await db.read { handle in
                    var rows: [Data] = []
                    for kind in Set(kinds) {
                        rows += try #sql("""
                            SELECT bytes FROM records WHERE kind = \(bind: kind.rawValue)
                            """, as: Data.self).fetchAll(handle)
                    }
                    return rows
                }
                return rows.compactMap(RecordEnvelope.init(storedBytes:)).sorted {
                    ($0.issuedAt, $0.id) < ($1.issuedAt, $1.id)
                }
            },
            isEmpty: {
                let any = try await db.read { handle in
                    try #sql("SELECT EXISTS(SELECT 1 FROM records)", as: Bool.self).fetchOne(handle)
                }
                return any != true
            },
            allReceived: { kinds in
                let rows = try await db.read { handle in
                    var rows: [(Data, Int64)] = []
                    for kind in Set(kinds) {
                        rows += try #sql("""
                            SELECT bytes, receivedAt FROM records WHERE kind = \(bind: kind.rawValue)
                            """, as: (Data, Int64).self).fetchAll(handle)
                    }
                    return rows
                }
                return rows
                    .compactMap { bytes, receivedAt in
                        RecordEnvelope(storedBytes: bytes).map {
                            StoredRecord($0, receivedAt: UInt64(bitPattern: receivedAt))
                        }
                    }
                    .sorted { ($0.envelope.issuedAt, $0.envelope.id) < ($1.envelope.issuedAt, $1.envelope.id) }
            },
            stamps: { scope, since in
                let rows = try await db.read { handle in
                    try #sql("""
                        SELECT id, issuedAt, kind FROM records
                        WHERE scope = \(bind: scope.wire) AND issuedAt >= \(Int64(bitPattern: since))
                        ORDER BY issuedAt, id
                        """, as: (Data, Int64, String).self).fetchAll(handle)
                }
                return rows.compactMap { id, issuedAt, kind in
                    guard let id = RecordID(id), let kind = RecordKind(rawValue: kind) else { return nil }
                    return RecordStamp(id: id, issuedAt: UInt64(bitPattern: issuedAt), kind: kind)
                }
            }
        )
    }

    /// A live store over a fresh in-memory database (tests, previews, the test host).
    public static func inMemory() throws -> RecordStore {
        .live(db: try openDatabase(atPath: ""))
    }
}

extension RecordStore: DependencyKey {
    /// Unimplemented: the app installs `.live(db:)` when it builds the store.
    public static let liveValue = RecordStore()
    public static let testValue = RecordStore()
}

extension DependencyValues {
    public var recordStore: RecordStore {
        get { self[RecordStore.self] }
        set { self[RecordStore.self] = newValue }
    }
}

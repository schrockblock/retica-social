import Foundation
import CryptoKit
import ComposableArchitecture
import SQLiteData
import SocialKernel

/// The photo files this phone holds, each named by the SHA-256 of its bytes, with which records
/// refer to each. My own posts' blobs (`mine`) are kept until the post is retracted; other people's
/// are a cache (`BlobRules.evictions`). `live(db:directory:)` keeps them on disk.
@DependencyClient
public struct BlobStore: Sendable {
    /// Stores `bytes` and returns their id. Bytes already held gain a reference from `record` and
    /// keep their first tier and author; `mine` is sticky (once true, it stays true).
    public var put: @Sendable (_ bytes: Data, _ tier: String, _ record: RecordID, _ author: IdentityHash,
                               _ mine: Bool) async throws -> BlobID
    /// The bytes of a blob, nil when it is not held.
    public var data: @Sendable (BlobID) async -> Data? = { _ in nil }
    /// The ids of every blob held.
    public var held: @Sendable () async -> Set<BlobID> = { [] }
    /// A row per blob held, least recently shown first, ties by id.
    public var rows: @Sendable () async -> [BlobRow] = { [] }
    /// The records that refer to a blob; empty when it is not held.
    public var refs: @Sendable (BlobID) async -> Set<RecordID> = { _ in [] }
    /// Marks a blob as shown at `now` (milliseconds since 1970).
    public var touch: @Sendable (BlobID, _ now: UInt64) async -> Void
    /// Drops `record`'s references, and deletes every blob left with none.
    public var unlink: @Sendable (_ record: RecordID) async -> Void
    /// Deletes these blobs and every reference to them.
    public var delete: @Sendable ([BlobID]) async -> Void
}

extension BlobStore {
    /// A store that keeps everything in memory (tests, previews, the test host).
    /// Keep the value to keep what it holds.
    public static func inMemory() -> BlobStore {
        struct Entry: Sendable {
            var bytes: Data
            var row: BlobRow
            var refs: Set<RecordID>
        }
        let entries = LockIsolated<[BlobID: Entry]>([:])
        return BlobStore(
            put: { bytes, tier, record, author, mine in
                let id = Data(SHA256.hash(data: bytes))
                entries.withValue { entries in
                    if var entry = entries[id] {
                        entry.refs.insert(record)
                        entry.row.mine = entry.row.mine || mine
                        entries[id] = entry
                    } else {
                        entries[id] = Entry(
                            bytes: bytes,
                            row: BlobRow(id: id, size: bytes.count, tier: tier, mine: mine, author: author, lastShown: 0),
                            refs: [record])
                    }
                }
                return id
            },
            data: { id in entries.value[id]?.bytes },
            held: { Set(entries.value.keys) },
            rows: {
                entries.value.values.map(\.row).sorted { a, b in
                    if a.lastShown != b.lastShown { return a.lastShown < b.lastShown }
                    return a.id.lexicographicallyPrecedes(b.id)
                }
            },
            refs: { id in entries.value[id]?.refs ?? [] },
            touch: { id, now in entries.withValue { $0[id]?.row.lastShown = now } },
            unlink: { record in
                entries.withValue { entries in
                    for (id, entry) in entries where entry.refs.contains(record) {
                        if entry.refs.count == 1 {
                            entries[id] = nil
                        } else {
                            entries[id]?.refs.remove(record)
                        }
                    }
                }
            },
            delete: { ids in entries.withValue { entries in for id in ids { entries[id] = nil } } }
        )
    }
}

extension BlobStore {
    /// The live store: each blob's bytes in `<directory>/<hex id>`, written atomically, with a row
    /// in `blobs` and a row per referring record in `blob_refs` (migration `2026-12-10 blobs`).
    /// `directory` is created when first needed.
    ///
    /// A row whose file is missing (deleted behind the app's back, or a write that never landed)
    /// is treated as not held and removed, with its references, by whichever call notices.
    public static func live(db: any DatabaseWriter, directory: URL) -> BlobStore {
        let files = BlobFiles(directory: directory)

        /// Removes rows (and their references) of blobs whose file is gone.
        @Sendable func forget(_ ids: [BlobID]) async {
            guard !ids.isEmpty else { return }
            try? await db.write { handle in
                for id in ids {
                    try #sql("DELETE FROM blobs WHERE id = \(id)").execute(handle)
                    try #sql("DELETE FROM blob_refs WHERE blob = \(id)").execute(handle)
                }
            }
        }

        /// Every row whose file exists, least recently shown first (ties by id); rows whose file is
        /// missing are removed.
        @Sendable func liveRows() async -> [BlobRow] {
            let stored = (try? await db.read { handle in
                try #sql("""
                    SELECT id, size, tier, mine, author, lastShown FROM blobs ORDER BY lastShown, id
                    """, as: (Data, Int64, String, Bool, Data, Int64).self).fetchAll(handle)
            }) ?? []
            var rows: [BlobRow] = []
            var missing: [BlobID] = []
            for (id, size, tier, mine, author, lastShown) in stored {
                guard files.exists(id), let author = IdentityHash(author) else {
                    missing.append(id)
                    continue
                }
                rows.append(BlobRow(id: id, size: Int(size), tier: tier, mine: mine, author: author,
                                    lastShown: UInt64(bitPattern: lastShown)))
            }
            await forget(missing)
            return rows
        }

        return BlobStore(
            put: { bytes, tier, record, author, mine in
                let id = Data(SHA256.hash(data: bytes))
                // The file first: a row without a file is "not held", a file without a row is only
                // wasted space until the next put of the same bytes.
                if !files.exists(id) { try files.write(bytes, id) }
                try await db.write { handle in
                    try #sql("""
                        INSERT OR IGNORE INTO blobs(id, size, tier, mine, author, lastShown)
                        VALUES (\(id), \(Int64(bytes.count)), \(bind: tier), \(mine), \(author.bytes), 0)
                        """).execute(handle)
                    if mine {
                        try #sql("UPDATE blobs SET mine = 1 WHERE id = \(id)").execute(handle)
                    }
                    try #sql("""
                        INSERT OR IGNORE INTO blob_refs(blob, record) VALUES (\(id), \(record.bytes))
                        """).execute(handle)
                }
                return id
            },
            data: { id in
                let known = (try? await db.read { handle in
                    try #sql("SELECT EXISTS(SELECT 1 FROM blobs WHERE id = \(id))", as: Bool.self).fetchOne(handle)
                }) ?? false
                guard known == true else { return nil }
                guard let bytes = files.read(id) else {
                    await forget([id])
                    return nil
                }
                return bytes
            },
            held: { Set(await liveRows().map(\.id)) },
            rows: { await liveRows() },
            refs: { id in
                let records = (try? await db.read { handle in
                    try #sql("SELECT record FROM blob_refs WHERE blob = \(id)", as: Data.self).fetchAll(handle)
                }) ?? []
                return Set(records.compactMap { RecordID($0) })
            },
            touch: { id, now in
                try? await db.write { handle in
                    try #sql("UPDATE blobs SET lastShown = \(Int64(bitPattern: now)) WHERE id = \(id)").execute(handle)
                }
            },
            unlink: { record in
                let orphans = (try? await db.write { handle -> [Data] in
                    let named = try #sql("SELECT blob FROM blob_refs WHERE record = \(record.bytes)",
                                         as: Data.self).fetchAll(handle)
                    try #sql("DELETE FROM blob_refs WHERE record = \(record.bytes)").execute(handle)
                    var orphans: [Data] = []
                    for blob in named {
                        let stillNamed = try #sql("SELECT EXISTS(SELECT 1 FROM blob_refs WHERE blob = \(blob))",
                                                  as: Bool.self).fetchOne(handle) ?? false
                        if !stillNamed {
                            try #sql("DELETE FROM blobs WHERE id = \(blob)").execute(handle)
                            orphans.append(blob)
                        }
                    }
                    return orphans
                }) ?? []
                for blob in orphans { files.remove(blob) }
            },
            delete: { ids in
                await forget(ids)
                for id in ids { files.remove(id) }
            }
        )
    }
}

/// The blob files of one directory, each named by the lowercase hex of its id.
private struct BlobFiles: Sendable {
    let directory: URL

    func url(_ id: BlobID) -> URL {
        directory.appendingPathComponent(id.map { String(format: "%02x", $0) }.joined(), isDirectory: false)
    }

    func exists(_ id: BlobID) -> Bool {
        FileManager.default.fileExists(atPath: url(id).path)
    }

    func read(_ id: BlobID) -> Data? {
        try? Data(contentsOf: url(id))
    }

    func write(_ bytes: Data, _ id: BlobID) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try bytes.write(to: url(id), options: .atomic)
    }

    func remove(_ id: BlobID) {
        try? FileManager.default.removeItem(at: url(id))
    }
}

extension BlobStore: DependencyKey {
    /// Unimplemented: the app installs `.live(db:directory:)` when it builds the store.
    public static let liveValue = BlobStore()
    public static var testValue: BlobStore { .inMemory() }
}

extension DependencyValues {
    public var blobStore: BlobStore {
        get { self[BlobStore.self] }
        set { self[BlobStore.self] = newValue }
    }
}

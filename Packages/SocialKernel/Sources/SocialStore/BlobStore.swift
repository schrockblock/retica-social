import Foundation
import CryptoKit
import ComposableArchitecture
import SocialKernel

/// The photo files this phone holds, each named by the SHA-256 of its bytes, with which records
/// refer to each. My own posts' blobs (`mine`) are kept until the post is retracted; other people's
/// are a cache (`BlobRules.evictions`). The live store arrives with the photos plan's Task 2.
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
    /// A store that keeps everything in memory (tests, and the app until the live store lands).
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

extension BlobStore: DependencyKey {
    /// Unimplemented: the app installs the live store (photos plan, Task 2).
    public static let liveValue = BlobStore()
    public static var testValue: BlobStore { .inMemory() }
}

extension DependencyValues {
    public var blobStore: BlobStore {
        get { self[BlobStore.self] }
        set { self[BlobStore.self] = newValue }
    }
}

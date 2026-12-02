import Foundation
import ComposableArchitecture
import SQLiteData
import SocialKernel

/// A person I blocked, and when (milliseconds since 1970).
public struct BlockedPerson: Equatable, Sendable, Identifiable {
    public var person: IdentityHash
    public var blockedAt: UInt64

    public var id: IdentityHash { person }

    public init(person: IdentityHash, blockedAt: UInt64) {
        self.person = person
        self.blockedAt = blockedAt
    }
}

/// The people I blocked. Local and never published: the row IS the block, and everything that
/// enforces it (the mesh decorator's set, the feature states, the notification snapshot) is
/// derived from these rows at launch and kept in step on every block and unblock. Blocking deletes
/// nothing. Adapted from ReTiCAMsgr's `BlockedPeer` (newest first; a second block keeps the first date).
@DependencyClient
public struct BlockStore: Sendable {
    /// Every block, newest first (ties by person).
    public var all: @Sendable () async throws -> [BlockedPerson]
    /// Records the block. Idempotent: blocking someone already blocked keeps the first date.
    public var block: @Sendable (_ person: IdentityHash, _ at: UInt64) async throws -> Void
    /// Removes the block, if any.
    public var unblock: @Sendable (_ person: IdentityHash) async throws -> Void
}

extension BlockStore {
    public static func live(db: any DatabaseWriter) -> BlockStore {
        BlockStore(
            all: {
                let rows = try await db.read { handle in
                    try #sql("SELECT person, blockedAt FROM blocks", as: (Data, Int64).self).fetchAll(handle)
                }
                return rows
                    .compactMap { person, at in
                        IdentityHash(person).map { BlockedPerson(person: $0, blockedAt: UInt64(bitPattern: at)) }
                    }
                    .sorted { $0.blockedAt != $1.blockedAt ? $0.blockedAt > $1.blockedAt : $0.person < $1.person }
            },
            block: { person, at in
                try await db.write { handle in
                    try #sql("""
                        INSERT OR IGNORE INTO blocks(person, blockedAt)
                        VALUES (\(person.bytes), \(Int64(bitPattern: at)))
                        """).execute(handle)
                }
            },
            unblock: { person in
                try await db.write { handle in
                    try #sql("DELETE FROM blocks WHERE person = \(person.bytes)").execute(handle)
                }
            }
        )
    }

    /// A live store over a fresh in-memory database (tests, previews, the test host).
    public static func inMemory() throws -> BlockStore {
        .live(db: try openDatabase(atPath: ""))
    }
}

extension BlockStore: DependencyKey {
    /// Unimplemented: the app installs `.live(db:)` when it builds the store.
    public static let liveValue = BlockStore()
    /// A fresh, empty in-memory store, so a test that never blocks need not install one.
    public static var testValue: BlockStore { try! .inMemory() }
}

extension DependencyValues {
    public var blockStore: BlockStore {
        get { self[BlockStore.self] }
        set { self[BlockStore.self] = newValue }
    }
}

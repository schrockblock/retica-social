import Foundation
import ComposableArchitecture
import SQLiteData
import SocialKernel

/// How far this phone has paged through each open circle's member list (`member_paging` table), so
/// paging resumes after a relaunch instead of starting over. One row per circle: the last author
/// fetched (`after`, nil before the first page) and whether the list has been read to its end.
@DependencyClient
public struct MemberPagingStore: Sendable {
    /// The saved position for `circle`, nil when paging it never started.
    public var cursor: @Sendable (_ circle: CircleID) async throws -> (after: IdentityHash?, done: Bool)?
    /// Saves the position for `circle` (replacing any earlier one).
    public var save: @Sendable (_ circle: CircleID, _ after: IdentityHash?, _ done: Bool) async throws -> Void
    /// Every circle whose paging started and is not done, by id.
    public var unfinished: @Sendable () async throws -> [CircleID] = { [] }
}

extension MemberPagingStore {
    public static func live(db: any DatabaseWriter) -> MemberPagingStore {
        MemberPagingStore(
            cursor: { circle in
                let row = try await db.read { handle in
                    try #sql("""
                        SELECT cursor, done FROM member_paging WHERE circle = \(circle.bytes)
                        """, as: (Data?, Int64).self).fetchOne(handle)
                }
                guard let (cursor, done) = row else { return nil }
                return (cursor.flatMap { IdentityHash($0) }, done != 0)
            },
            save: { circle, after, done in
                try await db.write { handle in
                    try #sql("""
                        INSERT OR REPLACE INTO member_paging(circle, cursor, done)
                        VALUES (\(circle.bytes), \(after?.bytes), \(done ? 1 : 0))
                        """).execute(handle)
                }
            },
            unfinished: {
                let rows = try await db.read { handle in
                    try #sql("""
                        SELECT circle FROM member_paging WHERE done = 0 ORDER BY circle
                        """, as: Data.self).fetchAll(handle)
                }
                return rows.compactMap { CircleID($0) }
            }
        )
    }

    /// A live store over a fresh in-memory database (tests). Keep the value to keep its rows (a
    /// relaunch in a test reuses it).
    public static func inMemory() throws -> MemberPagingStore {
        .live(db: try openDatabase(atPath: ""))
    }
}

extension MemberPagingStore: DependencyKey {
    /// Unimplemented: the app installs `.live(db:)` next to `RecordStore.live(db:)`.
    public static let liveValue = MemberPagingStore()
    /// In memory, so reducer tests that never asked for paging still run it harmlessly.
    public static var testValue: MemberPagingStore {
        (try? .inMemory()) ?? MemberPagingStore(cursor: { _ in nil }, save: { _, _, _ in }, unfinished: { [] })
    }
}

extension DependencyValues {
    public var memberPagingStore: MemberPagingStore {
        get { self[MemberPagingStore.self] }
        set { self[MemberPagingStore.self] = newValue }
    }
}

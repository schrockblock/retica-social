import Foundation
import SQLiteData

/// Opens (or creates) the ReticaSocial database at `path` and runs every migration it lacks.
/// `""` opens an in-memory database.
///
/// Migrations are append-only and named. NEVER edit or reorder a migration once it has shipped:
/// devices that already ran it will not run it again, so a change must be a new migration.
public func openDatabase(atPath path: String) throws -> any DatabaseWriter {
    let db = path.isEmpty ? try DatabaseQueue() : try DatabaseQueue(path: path)
    try socialMigrator.migrate(db)
    return db
}

/// Whether the database holds any record. A failed check counts as "data exists", so a launch
/// that cannot tell never mints an identity (fail closed).
public func databaseHasRecords(_ db: any DatabaseWriter) -> Bool {
    do {
        return try db.read { handle in
            try #sql("SELECT EXISTS(SELECT 1 FROM records)", as: Bool.self).fetchOne(handle) ?? true
        }
    } catch {
        return true
    }
}

var socialMigrator: DatabaseMigrator {
    var migrator = DatabaseMigrator()
    migrator.registerMigration("2026-12-01 records") { db in
        try #sql("""
            CREATE TABLE records(
              id BLOB PRIMARY KEY NOT NULL,
              scope TEXT NOT NULL,
              kind TEXT NOT NULL,
              author BLOB NOT NULL,
              issuedAt INTEGER NOT NULL,
              receivedAt INTEGER NOT NULL,
              bytes BLOB NOT NULL)
            """).execute(db)
        try #sql("CREATE INDEX records_by_scope ON records(scope, issuedAt)").execute(db)
        try #sql("CREATE INDEX records_by_kind ON records(kind)").execute(db)
    }
    migrator.registerMigration("2026-12-02 blocks") { db in
        try #sql("""
            CREATE TABLE blocks(
              person BLOB PRIMARY KEY NOT NULL,
              blockedAt INTEGER NOT NULL)
            """).execute(db)
    }
    migrator.registerMigration("2026-12-02 outbox") { db in
        try #sql("""
            CREATE TABLE outbox(
              record BLOB NOT NULL,
              recipient BLOB NOT NULL,
              createdAt INTEGER NOT NULL,
              attempts INTEGER NOT NULL DEFAULT 0,
              lastTriedAt INTEGER NOT NULL DEFAULT 0,
              PRIMARY KEY(record, recipient))
            """).execute(db)
        try #sql("CREATE INDEX outbox_by_recipient ON outbox(recipient)").execute(db)
    }
    migrator.registerMigration("2026-12-02 member paging") { db in
        try #sql("""
            CREATE TABLE member_paging(
              circle BLOB PRIMARY KEY NOT NULL,
              cursor BLOB,
              done INTEGER NOT NULL DEFAULT 0)
            """).execute(db)
    }
    migrator.registerMigration("2026-12-10 blobs") { db in
        // A photo file this phone holds (the bytes are on disk, named by the hex of `id`), and
        // which records refer to it.
        try #sql("""
            CREATE TABLE blobs(
              id BLOB PRIMARY KEY NOT NULL,
              size INTEGER NOT NULL,
              tier TEXT NOT NULL,
              mine INTEGER NOT NULL DEFAULT 0,
              author BLOB NOT NULL,
              lastShown INTEGER NOT NULL DEFAULT 0)
            """).execute(db)
        try #sql("""
            CREATE TABLE blob_refs(
              blob BLOB NOT NULL,
              record BLOB NOT NULL,
              PRIMARY KEY(blob, record))
            """).execute(db)
        try #sql("CREATE INDEX blob_refs_by_record ON blob_refs(record)").execute(db)
    }
    return migrator
}

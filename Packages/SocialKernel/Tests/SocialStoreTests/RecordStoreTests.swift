import Foundation
import Testing
import SocialKernel
@testable import SocialStore

private struct Text: Codable, Equatable, Sendable { var text: String }

@Suite struct RecordStoreTests {
    let signer = Signer.ephemeral()
    let store: RecordStore

    init() throws {
        store = try RecordStore.inMemory()
    }

    func record(_ text: String, scope: Scope, at issuedAt: UInt64, kind: RecordKind = .post) throws -> RecordEnvelope {
        try #require(RecordEnvelope(try signer.sign(Text(text: text), kind: kind, scope: scope, issuedAt: issuedAt)))
    }

    @Test func appendingTheSameRecordTwiceStoresOneRow() async throws {
        let scope = Scope.publicLog(signer.identity)
        let one = try record("a", scope: scope, at: 10)
        #expect(try await store.append(one, 100) == true)
        #expect(try await store.append(one, 200) == false)
        #expect(try await store.records(scope) == [one])
        #expect(try await store.record(one.id) == one)
    }

    @Test func recordsReturnsOnlyThatScopeAscending() async throws {
        let mine = Scope.publicLog(signer.identity)
        let circle = Scope.circle(CircleID.random())
        let late = try record("late", scope: mine, at: 30)
        let early = try record("early", scope: mine, at: 10)
        let middle = try record("middle", scope: mine, at: 20)
        let elsewhere = try record("elsewhere", scope: circle, at: 15)
        for envelope in [late, early, elsewhere, middle] {
            _ = try await store.append(envelope, 1)
        }
        #expect(try await store.records(mine) == [early, middle, late])
        #expect(try await store.records(circle) == [elsewhere])
        #expect(try await store.records(.publicLog(Signer.ephemeral().identity)).isEmpty)
    }

    @Test func recordIDsSinceExcludesOlderRecords() async throws {
        let scope = Scope.circle(CircleID.random())
        let old = try record("old", scope: scope, at: 99)
        let edge = try record("edge", scope: scope, at: 100)
        let new = try record("new", scope: scope, at: 101)
        let otherScope = try record("other", scope: .publicLog(signer.identity), at: 500)
        for envelope in [new, old, edge, otherScope] {
            _ = try await store.append(envelope, 1)
        }
        #expect(try await store.recordIDs(scope, 100) == [edge.id, new.id])
        #expect(try await store.recordIDs(scope, 0) == [old.id, edge.id, new.id])
    }

    @Test func isEmptyFlipsAfterTheFirstAppend() async throws {
        #expect(try await store.isEmpty() == true)
        _ = try await store.append(try record("a", scope: .publicLog(signer.identity), at: 1), 1)
        #expect(try await store.isEmpty() == false)
    }

    @Test func allFiltersByKind() async throws {
        let scope = Scope.publicLog(signer.identity)
        let post = try record("post", scope: scope, at: 2)
        let profile = try record("profile", scope: scope, at: 1, kind: .profile)
        _ = try await store.append(post, 1)
        _ = try await store.append(profile, 1)
        #expect(try await store.all([.profile]) == [profile])
        #expect(try await store.all([.post, .profile]) == [profile, post])
        #expect(try await store.all([]) == [])
    }

    @Test func databaseHasRecordsMatchesContents() async throws {
        let db = try openDatabase(atPath: "")
        #expect(databaseHasRecords(db) == false)
        let store = RecordStore.live(db: db)
        _ = try await store.append(try record("a", scope: .publicLog(signer.identity), at: 1), 1)
        #expect(databaseHasRecords(db) == true)
    }

    @Test func reopeningAFileRunsNoMigrationTwice() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "ReticaSocialTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "social.sqlite").path
        let envelope = try record("kept", scope: .publicLog(signer.identity), at: 1)
        do {
            let store = RecordStore.live(db: try openDatabase(atPath: path))
            _ = try await store.append(envelope, 1)
        }
        let reopened = RecordStore.live(db: try openDatabase(atPath: path))
        #expect(try await reopened.record(envelope.id) == envelope)
    }
}

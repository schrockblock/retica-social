import Foundation
import Testing
import SocialKernel
@testable import SocialStore

/// The block list's storage: the rows behind `Me > Blocked people` and every block the app enforces.
@Suite struct BlockStoreTests {
    let ada = Signer.ephemeral().identity
    let bob = Signer.ephemeral().identity
    let cal = Signer.ephemeral().identity

    @Test func blocksListNewestFirst() async throws {
        let store = try BlockStore.inMemory()
        try await store.block(ada, 10)
        try await store.block(bob, 30)
        try await store.block(cal, 20)
        #expect(try await store.all().map(\.person) == [bob, cal, ada])
        #expect(try await store.all().map(\.blockedAt) == [30, 20, 10])
    }

    @Test func blockingAgainKeepsTheFirstDate() async throws {
        let store = try BlockStore.inMemory()
        try await store.block(ada, 10)
        try await store.block(ada, 99)
        #expect(try await store.all() == [BlockedPerson(person: ada, blockedAt: 10)])
    }

    @Test func unblockRemovesOnlyThatPerson() async throws {
        let store = try BlockStore.inMemory()
        try await store.block(ada, 10)
        try await store.block(bob, 20)
        try await store.unblock(ada)
        try await store.unblock(cal)
        #expect(try await store.all() == [BlockedPerson(person: bob, blockedAt: 20)])
    }

    /// The block survives the app quitting: a new store over the same database file still has it.
    @Test func aBlockSurvivesReopeningTheDatabase() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "ReticaSocialTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "social.sqlite").path
        do {
            let store = BlockStore.live(db: try openDatabase(atPath: path))
            try await store.block(ada, 10)
        }
        let reopened = BlockStore.live(db: try openDatabase(atPath: path))
        #expect(try await reopened.all() == [BlockedPerson(person: ada, blockedAt: 10)])
    }
}

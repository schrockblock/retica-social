import Foundation
import CryptoKit
import Testing
import SocialKernel
@testable import SocialStore

/// The live blob store: photo files on disk beside the database, a row per blob and a row per
/// (blob, record) reference.
///
/// | What a person can say                                   | Boundary                          | Test |
/// |---------------------------------------------------------|-----------------------------------|------|
/// | A photo I stored is there, byte for byte                 | held / never stored               | putThenData |
/// | The same photo in two posts is kept once                 | one ref / two refs                | sameBytesTwiceIsOneBlobWithTwoRefs |
/// | Retracting one of two posts keeps the photo              | a ref left / the last ref         | unlinkOfOneRefKeepsTheBlob, unlinkOfTheLastRefDeletesTheFile |
/// | My own photo stays mine                                  | mine first / mine second / never  | mineIsSticky |
/// | A file that vanished is not offered                      | file present / file missing       | aMissingFileIsNotHeld |
/// | What I looked at longest ago is listed first             | never shown / shown / shown later | touchOrdersRows |
/// | Photos are still there after the app restarts            | same process / reopened           | survivesReopen |
/// | Dropping a photo removes its file and its references     | deleted / kept                    | deleteRemovesTheFileAndItsRefs |
@Suite struct BlobStoreTests {
    let ada = Signer.ephemeral().identity
    let bob = Signer.ephemeral().identity
    let postA = RecordID(unchecked: Data(repeating: 0xA1, count: 32))
    let postB = RecordID(unchecked: Data(repeating: 0xB2, count: 32))
    let directory: URL
    let databasePath: String

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appending(path: "ReticaSocialBlobTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        databasePath = directory.appending(path: "social.sqlite").path
    }

    private var blobs: URL { directory.appending(path: "blobs") }

    private func open() throws -> BlobStore {
        BlobStore.live(db: try openDatabase(atPath: databasePath), directory: blobs)
    }

    private func cleanUp() { try? FileManager.default.removeItem(at: directory) }

    private func filesOnDisk() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: blobs.path)) ?? []).sorted()
    }

    private func bytes(_ seed: UInt8, count: Int = 100) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0) &+ seed })
    }

    @Test func putThenData() async throws {
        defer { cleanUp() }
        let store = try open()
        let photo = bytes(1)
        let id = try await store.put(photo, "thumb", postA, ada, false)
        #expect(id == Data(SHA256.hash(data: photo)))
        #expect(await store.data(id) == photo)
        #expect(await store.held() == [id])
        #expect(await store.rows() == [BlobRow(id: id, size: 100, tier: "thumb", mine: false, author: ada, lastShown: 0)])
        #expect(await store.refs(id) == [postA])
        // The file is named by the hex of its id and holds exactly the bytes.
        let name = id.map { String(format: "%02x", $0) }.joined()
        #expect(filesOnDisk() == [name])
        #expect(try Data(contentsOf: blobs.appending(path: name)) == photo)
        // Never stored: not held.
        let other = Data(SHA256.hash(data: bytes(2)))
        #expect(await store.data(other) == nil)
        #expect(await store.refs(other).isEmpty)
    }

    @Test func sameBytesTwiceIsOneBlobWithTwoRefs() async throws {
        defer { cleanUp() }
        let store = try open()
        let photo = bytes(3)
        let first = try await store.put(photo, "screen", postA, ada, false)
        let second = try await store.put(photo, "full", postB, bob, false)
        #expect(first == second)
        #expect(await store.held() == [first])
        #expect(await store.refs(first) == [postA, postB])
        // The first tier and author are kept.
        #expect(await store.rows() == [BlobRow(id: first, size: 100, tier: "screen", mine: false, author: ada, lastShown: 0)])
        #expect(filesOnDisk().count == 1)
    }

    @Test func unlinkOfOneRefKeepsTheBlob() async throws {
        defer { cleanUp() }
        let store = try open()
        let photo = bytes(4)
        let id = try await store.put(photo, "thumb", postA, ada, false)
        _ = try await store.put(photo, "thumb", postB, ada, false)
        await store.unlink(postA)
        #expect(await store.data(id) == photo)
        #expect(await store.refs(id) == [postB])
        #expect(filesOnDisk().count == 1)
    }

    @Test func unlinkOfTheLastRefDeletesTheFile() async throws {
        defer { cleanUp() }
        let store = try open()
        let shared = bytes(5)
        let only = bytes(6)
        let sharedID = try await store.put(shared, "thumb", postA, ada, false)
        _ = try await store.put(shared, "thumb", postB, ada, false)
        let onlyID = try await store.put(only, "screen", postA, ada, true)
        await store.unlink(postA)
        // The blob only post A named is gone, file and all, even though it was mine.
        #expect(await store.data(onlyID) == nil)
        #expect(await store.held() == [sharedID])
        #expect(await store.refs(onlyID).isEmpty)
        #expect(filesOnDisk() == [sharedID.map { String(format: "%02x", $0) }.joined()])
        // The last reference of the shared one.
        await store.unlink(postB)
        #expect(await store.held().isEmpty)
        #expect(await store.rows().isEmpty)
        #expect(filesOnDisk().isEmpty)
    }

    @Test func mineIsSticky() async throws {
        defer { cleanUp() }
        let store = try open()
        let first = bytes(7)
        let second = bytes(8)
        let never = bytes(9)
        // Mine at first, then stored again as not mine: stays mine.
        let a = try await store.put(first, "thumb", postA, ada, true)
        _ = try await store.put(first, "thumb", postB, ada, false)
        // Not mine at first, then mine: becomes mine.
        let b = try await store.put(second, "thumb", postA, ada, false)
        _ = try await store.put(second, "thumb", postB, ada, true)
        // Never mine.
        let c = try await store.put(never, "thumb", postA, ada, false)
        let mine = Dictionary(uniqueKeysWithValues: await store.rows().map { ($0.id, $0.mine) })
        #expect(mine == [a: true, b: true, c: false])
    }

    @Test func aMissingFileIsNotHeld() async throws {
        defer { cleanUp() }
        let store = try open()
        let gone = bytes(10)
        let kept = bytes(11)
        let goneID = try await store.put(gone, "thumb", postA, ada, false)
        let keptID = try await store.put(kept, "thumb", postA, ada, false)
        try FileManager.default.removeItem(at: blobs.appending(path: goneID.map { String(format: "%02x", $0) }.joined()))

        #expect(await store.data(goneID) == nil)
        #expect(await store.held() == [keptID])
        #expect(await store.rows().map(\.id) == [keptID])
        #expect(await store.refs(goneID).isEmpty, "the row and its references are removed")
        #expect(await store.data(keptID) == kept)
        // Storing it again brings it back.
        _ = try await store.put(gone, "thumb", postB, ada, false)
        #expect(await store.data(goneID) == gone)
        #expect(await store.refs(goneID) == [postB])
    }

    /// `held()` alone notices a missing file (no `data` call first).
    @Test func heldDropsARowWhoseFileIsMissing() async throws {
        defer { cleanUp() }
        let store = try open()
        let id = try await store.put(bytes(12), "thumb", postA, ada, false)
        try FileManager.default.removeItem(at: blobs.appending(path: id.map { String(format: "%02x", $0) }.joined()))
        #expect(await store.held().isEmpty)
        #expect(await store.refs(id).isEmpty)
    }

    @Test func touchOrdersRows() async throws {
        defer { cleanUp() }
        let store = try open()
        let a = try await store.put(bytes(13), "thumb", postA, ada, false)
        let b = try await store.put(bytes(14), "thumb", postA, ada, false)
        let c = try await store.put(bytes(15), "thumb", postA, ada, false)
        await store.touch(a, 300)
        await store.touch(b, 100)
        // c never shown (0), then b (100), then a (300).
        #expect(await store.rows().map(\.id) == [c, b, a])
        #expect(await store.rows().map(\.lastShown) == [0, 100, 300])
        await store.touch(c, 200)
        #expect(await store.rows().map(\.id) == [b, c, a])
    }

    @Test func survivesReopen() async throws {
        defer { cleanUp() }
        let photo = bytes(16, count: 5_000)
        let id: BlobID
        do {
            let store = try open()
            id = try await store.put(photo, "full", postA, ada, true)
            await store.touch(id, 42)
        }
        let reopened = try open()
        #expect(await reopened.data(id) == photo)
        #expect(await reopened.held() == [id])
        #expect(await reopened.refs(id) == [postA])
        #expect(await reopened.rows() == [BlobRow(id: id, size: 5_000, tier: "full", mine: true, author: ada, lastShown: 42)])
    }

    @Test func deleteRemovesTheFileAndItsRefs() async throws {
        defer { cleanUp() }
        let store = try open()
        let dropped = try await store.put(bytes(17), "full", postA, ada, false)
        let kept = try await store.put(bytes(18), "thumb", postA, ada, false)
        await store.delete([dropped])
        #expect(await store.data(dropped) == nil)
        #expect(await store.refs(dropped).isEmpty)
        #expect(await store.held() == [kept])
        #expect(filesOnDisk() == [kept.map { String(format: "%02x", $0) }.joined()])
    }
}

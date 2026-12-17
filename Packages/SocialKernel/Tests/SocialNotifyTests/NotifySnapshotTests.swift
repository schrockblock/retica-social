import Foundation
import Testing
@testable import SocialNotify

@Suite struct NotifySnapshotTests {
    typealias F = NotifyFixture

    func tempDirectory() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "social-notify-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    @Test func roundTripsThroughTheStore() throws {
        let store = NotifySnapshotStore(directory: tempDirectory())
        #expect(store.load() == nil)                     // missing file
        #expect(try store.save(F.snapshot))
        #expect(store.load() == F.snapshot)
        #expect(store.url.lastPathComponent == "notify-snapshot.json")
    }

    /// Each change rewrites the whole file in place of the old one (no torn or leftover files);
    /// an unchanged snapshot is not rewritten.
    @Test func rewriteReplacesTheFileAtomically() throws {
        let directory = tempDirectory()
        let store = NotifySnapshotStore(directory: directory)
        var snapshot = F.snapshot
        #expect(try store.save(snapshot))
        snapshot.friends.append(F.bo.hash)
        snapshot.names[F.hex(F.bo.hash)] = "Bo B."
        #expect(try store.save(snapshot))
        #expect(store.load() == snapshot)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))
                == ["notify-snapshot.json"])
        #expect(try store.save(snapshot) == false)
        #expect(store.load() == snapshot)
    }

    @Test func corruptOrOtherVersionLoadsAsNil() throws {
        let directory = tempDirectory()
        let store = NotifySnapshotStore(directory: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: store.url)
        #expect(store.load() == nil)
        var future = F.snapshot
        future.version = NotifySnapshot.currentVersion + 1
        let encoder = JSONEncoder()
        try encoder.encode(future).write(to: store.url)
        #expect(store.load() == nil)
        var past = F.snapshot
        past.version = 1
        try encoder.encode(past).write(to: store.url)
        #expect(store.load() == nil)
    }

    /// Public groups round-trip: a large one keeps no members, and `threads` survive.
    @Test func publicGroupsAndThreadsRoundTrip() throws {
        let store = NotifySnapshotStore(directory: tempDirectory())
        #expect(try store.save(F.publicSnapshot))
        let loaded = try #require(store.load())
        #expect(loaded == F.publicSnapshot)
        #expect(loaded.circles[F.hex(F.townSquare)]?.large == true)
        #expect(loaded.circles[F.hex(F.townSquare)]?.members.isEmpty == true)
        #expect(loaded.threads == [F.threadPost])
        // A large circle never carries members, even when handed some.
        #expect(NotifySnapshot.CircleInfo(name: "x", kind: .open, members: [F.me.hash], large: true).members.isEmpty)
    }

    /// The file format the app writes and the extension reads: these keys and encodings are
    /// frozen (Data as base64, dictionary keys as lowercase hex, circle kinds by name).
    @Test func fileFormatIsPinned() throws {
        let json = """
        {"blocked":["AAAAAAAAAAAAAAAAAAAAAg=="],"circles":{"47474747474747474747474747474747":\
        {"kind":"group","large":false,"members":["AQEBAQEBAQEBAQEBAQEBAQ=="],"name":"Hill Street"},\
        "54545454545454545454545454545454":{"kind":"open","large":true,"members":[],"name":"Town Square"}},\
        "friends":["AQEBAQEBAQEBAQEBAQEBAQ=="],"keys":{"01010101010101010101010101010101":"AAE="},\
        "me":"AAAAAAAAAAAAAAAAAAAAAQ==","myPosts":["oQ=="],"names":{"01010101010101010101010101010101":"Ada"},\
        "threads":["ww=="],"version":2}
        """
        let decoded = try JSONDecoder().decode(NotifySnapshot.self, from: Data(json.utf8))
        let ada = Data(repeating: 1, count: 16)
        var me = Data(repeating: 0, count: 16); me[15] = 1
        var blocked = Data(repeating: 0, count: 16); blocked[15] = 2
        let expected = NotifySnapshot(
            me: me, friends: [ada], blocked: [blocked], names: [F.hex(ada): "Ada"],
            circles: [F.hex(Data(repeating: 0x47, count: 16)): .init(name: "Hill Street", kind: .group, members: [ada]),
                      F.hex(Data(repeating: 0x54, count: 16)): .init(name: "Town Square", kind: .open, members: [],
                                                                     large: true)],
            myPosts: [Data([0xA1])], threads: [Data([0xC3])], keys: [F.hex(ada): Data([0, 1])])
        #expect(decoded == expected)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        #expect(String(decoding: try encoder.encode(expected), as: UTF8.self) == json)
    }

    /// A version-2 file written before `going` existed still loads, through the store, with no
    /// events; an empty `going` is written as no key at all, so such a file is unchanged.
    @Test func aFileWithoutGoingStillLoads() throws {
        let directory = tempDirectory()
        let store = NotifySnapshotStore(directory: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let json = #"{"blocked":[],"circles":{},"friends":[],"keys":{},"me":"AAAAAAAAAAAAAAAAAAAAAQ==","myPosts":[],"names":{},"threads":[],"version":2}"#
        try Data(json.utf8).write(to: store.url)
        let loaded = try #require(store.load())
        #expect(loaded.going == nil)
        #expect(NotifySnapshot.currentVersion == 2)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        #expect(String(decoding: try encoder.encode(NotifySnapshot(me: loaded.me, going: [:])), as: UTF8.self) == json)
    }

    /// The `going` key's format is pinned: post id hex to the host (base64) and title.
    @Test func goingIsPinnedAndRoundTrips() throws {
        let json = #"{"blocked":[],"circles":{},"friends":[],"going":{"e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1":{"host":"AQEBAQEBAQEBAQEBAQEBAQ==","title":"Potluck"}},"keys":{},"me":"AAAAAAAAAAAAAAAAAAAAAQ==","myPosts":[],"names":{},"threads":[],"version":2}"#
        var me = Data(repeating: 0, count: 16); me[15] = 1
        let expected = NotifySnapshot(
            me: me, going: [F.hex(Data(repeating: 0xE1, count: 32)): .init(host: Data(repeating: 1, count: 16),
                                                                            title: "Potluck")])
        #expect(try JSONDecoder().decode(NotifySnapshot.self, from: Data(json.utf8)) == expected)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        #expect(String(decoding: try encoder.encode(expected), as: UTF8.self) == json)
        let store = NotifySnapshotStore(directory: tempDirectory())
        #expect(try store.save(expected))
        #expect(store.load() == expected)
    }
}

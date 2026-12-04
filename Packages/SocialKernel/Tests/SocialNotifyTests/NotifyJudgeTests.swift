import Foundation
import CryptoKit
import Testing
import ReTiCA
@testable import SocialNotify

// MARK: - Scenario matrix (written before the tests)
//
// One person ("me") receives one pushed packet. The packet goes the whole extension path:
// raw Reticulum DATA packet to my reticasocial.sync -> PushedPacket.decode (decrypt, verify) ->
// NotifyJudge.decide. Asserted: the banner title and body, or silent.
//
// Who sends it:
//   Ada  friend; member of group "Hill Street"; key in snapshot; named.
//   Bo   group co-member of Hill Street, not a friend; key in snapshot; named.
//   Cy   stranger: not a friend, in no circle, no key, no name (named by first 8 hex: <cy8>).
//   Dee  blocked; also a friend and a Hill Street member (blocking must win); key in snapshot.
// P = "Bread at the corner shop" (post text), C = "Still warm?" (comment text).
//
// Record (scope)                            | Ada inline / nudge                         | Bo inline / nudge                          | Cy inline / nudge                       | Dee
// ------------------------------------------|--------------------------------------------|--------------------------------------------|-----------------------------------------|-------
// post (sender's Friends circle)            | "Ada posted" P / "Ada posted" ""           | silent / silent (not a friend)             | silent / silent (a)                     | silent
// post (sender's public log)                | "Ada posted" P / "Ada posted" ""           | silent / silent (not a friend)             | silent / silent (a)                     | silent
// post (group Hill Street)                  | "Ada posted in Hill Street" P / ... ""     | "Bo posted in Hill Street" P / ... ""      | silent (not a member) / silent (a)      | silent
// comment on my post (Hill Street)          | "Ada commented on your post" C / silent (b)| "Bo commented on your post" C / silent (b) | silent (neither) / silent (a)           | silent
// comment on another's post (Hill Street)   | silent / silent (b)                        | silent / silent (b)                        | silent / silent (a)                     | silent
// comment in my Friends circle (c)          | "Ada commented on your post" C / ... ""    | silent / silent (not a friend or member)   | silent / silent (a)                     | silent
// reaction (Hill Street)                    | silent / silent                            | silent / silent                            | silent / silent (a)                     | silent
// retract (Hill Street)                     | silent / silent                            | silent / silent                            | silent / silent (a)                     | silent
// roster (Hill Street)                      | silent / silent                            | silent / silent                            | silent / silent (a)                     | silent
// leave (Hill Street)                       | silent / silent                            | silent / silent                            | silent / silent (a)                     | silent
// friendRequest (direct, to me)             | "Ada sent you a friend request" "" / same  | "Bo sent you a friend request" "" / same   | "<cy8> sent you a friend request" "" / silent (a) | silent
// friendAccept (direct, to me)              | "Ada accepted your friend request" "" / same | "Bo accepted your friend request" "" / same | "<cy8> accepted your friend request" "" / silent (a) | silent
// unfriend (direct, to me)                  | silent / silent                            | silent / silent                            | silent / silent (a)                     | silent
// profile (sender's public log)             | silent / silent                            | silent / silent                            | silent / silent (a)                     | silent
// Dee column: silent in both forms for every row (blocked wins over friend and member).
//
// (a) A stranger's nudge cannot be verified (no public key in the snapshot), so it never decodes:
//     silent. Friend requests are always delivered inline (the note is capped at 140 characters),
//     so the "stranger + nudge" friend-request cell is the unverifiable case, not a lost banner.
// (b) A nudge names no post, so in a group it cannot be known to be a comment on my post: silent.
// (c) Only I post in my own Friends circle, so any comment there is on my post, nudge included.
//
// Outside the matrix (separate tests): no snapshot ("New activity", never content, any kind);
// my own packet; a packet for another destination or my lxmf.delivery; a packet that does not
// decrypt; malformed bodies; the 140-character cut on both sides; the handler.
//
// Not modelled: the ratchet ring (the extension decrypts with the identity key only, as Nbhd's
// does), the hub's push framing beyond PushPayload, the real keychain and app-group container.

// MARK: - Fixtures (shared by every file in this target)

/// The cast, the snapshot "me" holds, and builders for signed records and pushed packets, made
/// with ReTiCA's `Identity` directly (this target cannot import SocialKernel), following the
/// preamble documented in SocialKernel/SignedRecord.swift.
enum NotifyFixture {
    static let me = Identity()
    static let ada = Identity()
    static let bo = Identity()
    static let cy = Identity()
    static let dee = Identity()
    static let group = Data(repeating: 0x47, count: 16)
    static let myPost = Data(repeating: 0xA1, count: 32)
    static let otherPost = Data(repeating: 0xB2, count: 32)
    static let postText = "Bread at the corner shop"
    static let commentText = "Still warm?"

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
    static var cy8: String { String(hex(cy.hash).prefix(8)) }

    static func friendsCircle(of owner: Data) -> Data {
        Data(SHA256.hash(data: Data("friends".utf8) + owner).prefix(16))
    }

    static var snapshot: NotifySnapshot {
        NotifySnapshot(
            me: me.hash,
            friends: [ada.hash, dee.hash],
            blocked: [dee.hash],
            names: [hex(ada.hash): "Ada", hex(bo.hash): "Bo", hex(dee.hash): "Dee", hex(me.hash): "Me"],
            circles: [
                hex(group): .init(name: "Hill Street", kind: .group,
                                  members: [me.hash, ada.hash, bo.hash, dee.hash]),
                hex(friendsCircle(of: me.hash)): .init(name: "Friends", kind: .friends,
                                                        members: [me.hash, ada.hash, dee.hash]),
            ],
            myPosts: [myPost],
            keys: [hex(ada.hash): ada.publicKey, hex(bo.hash): bo.publicKey, hex(dee.hash): dee.publicKey])
    }

    // Scope wires, as SocialKernel's `Scope.wire`.
    static func publicLog(_ owner: Identity) -> String { "p:" + hex(owner.hash) }
    static func circle(_ id: Data) -> String { "c:" + hex(id) }
    static func direct(_ a: Identity, _ b: Identity) -> String {
        let (x, y) = (hex(a.hash), hex(b.hash))
        return x < y ? "d:\(x):\(y)" : "d:\(y):\(x)"
    }

    // Bodies, mirroring SocialKernel's body types field for field.
    struct Post: Codable { var text: String; var blobs: [Data] = [] }                        // PostBody
    struct Comment: Codable { var post: String; var text: String }                           // CommentBody
    struct Reaction: Codable { var target: String; var emoji: String }                       // ReactionBody
    struct Retract: Codable { var target: String }                                           // RetractBody
    struct Roster: Codable {                                                                 // RosterBody
        var circle: String; var kind: String; var name: String; var members: [String]; var revision: UInt64
    }
    struct Leave: Codable { var circle: String }                                             // LeaveBody
    struct FriendRequest: Codable { var to: String; var note: String = "" }                  // FriendRequestBody
    struct To: Codable { var to: String }                                    // FriendAcceptBody, UnfriendBody
    struct Profile: Codable { var displayName: String; var bio: String = "" }                // ProfileBody

    private struct Record<Body: Codable>: Codable {
        var id: String
        var author: String
        var authorPublicKey: Data
        var scope: String
        var kind: String
        var issuedAt: UInt64
        var body: Body
        var signature: Data
    }

    static func canonical<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    /// A `SignedRecord` JSON signed by `author`: preamble = key ‖ scope ‖ 0 ‖ kind ‖ 0 ‖
    /// issuedAt(BE) ‖ canonical body; id = SHA-256(preamble).
    static func record<Body: Codable>(_ body: Body, kind: String, scope: String, by author: Identity,
                                      issuedAt: UInt64 = 1_764_547_200_000) throws -> Data {
        var preamble = author.publicKey
        preamble.append(contentsOf: Array(scope.utf8)); preamble.append(0)
        preamble.append(contentsOf: Array(kind.utf8)); preamble.append(0)
        for shift in stride(from: 56, through: 0, by: -8) {
            preamble.append(UInt8(truncatingIfNeeded: issuedAt >> UInt64(shift)))
        }
        preamble.append(try canonical(body))
        return try canonical(Record(
            id: hex(Data(SHA256.hash(data: preamble))), author: hex(author.hash), authorPublicKey: author.publicKey,
            scope: scope, kind: kind, issuedAt: issuedAt, body: body, signature: author.sign(preamble)))
    }

    /// The sync packet's plaintext for `recipient`, inline or nudge, as the sender's mesh builds it.
    static func plaintext(_ recordJSON: Data, by sender: Identity, nudge: Bool, to recipient: Identity = me,
                          kind: String, scope: String) throws -> Data {
        let syncHash = SocialSyncDestination.hash(forIdentityHash: recipient.hash)
        let packet: SyncPacket = nudge
            ? .nudge(scopeWire: scope, recordID: Data(SHA256.hash(data: recordJSON)), sender: sender.hash, kind: kind)
            : .inline(recordJSON: recordJSON)
        return try #require(packet.encoded(signingWith: sender.sign, recipientSyncHash: syncHash))
    }

    /// `plaintext` as a raw Reticulum DATA packet encrypted to `recipient`'s `appName.aspects`.
    static func raw(_ plaintext: Data, to recipient: Identity = me, appName: String = SocialConfig.appName,
                    aspects: [String] = SocialConfig.aspects) throws -> Data {
        let destination = try #require(Destination(kind: .single, direction: .in, appName: appName,
                                                   aspects: aspects, identity: recipient))
        return try Packet.data(to: destination, plaintext: plaintext).packed()
    }

    /// A whole pushed packet carrying `body` as a record of `kind` in `scope`.
    static func pushed<Body: Codable>(_ body: Body, kind: String, scope: String, by sender: Identity,
                                      nudge: Bool = false, to recipient: Identity = me) throws -> Data {
        let json = try record(body, kind: kind, scope: scope, by: sender)
        return try raw(try plaintext(json, by: sender, nudge: nudge, to: recipient, kind: kind, scope: scope),
                       to: recipient)
    }

    /// The extension path for one raw packet: decode, then judge (`nil` if it did not decode).
    static func judge(_ raw: Data, snapshot: NotifySnapshot? = snapshot) -> NotifyDecision? {
        PushedPacket.decode(raw: raw, identity: me, snapshot: snapshot)
            .map { NotifyJudge.decide($0, snapshot: snapshot) }
    }
}

// MARK: - The matrix as data

enum Who: String, CaseIterable, Sendable { case ada, bo, cy, dee
    var identity: Identity {
        switch self {
        case .ada: NotifyFixture.ada
        case .bo: NotifyFixture.bo
        case .cy: NotifyFixture.cy
        case .dee: NotifyFixture.dee
        }
    }
    var name: String {
        switch self {
        case .ada: "Ada"
        case .bo: "Bo"
        case .cy: NotifyFixture.cy8
        case .dee: "Dee"
        }
    }
}

enum Variant: String, CaseIterable, Sendable {
    case friendsCirclePost, publicLogPost, groupPost, commentOnMyPost, commentOnOthersPost,
         commentInMyFriendsCircle, reaction, retract, roster, leave, friendRequest, friendAccept,
         unfriend, profile

    var kind: String {
        switch self {
        case .friendsCirclePost, .publicLogPost, .groupPost: "post"
        case .commentOnMyPost, .commentOnOthersPost, .commentInMyFriendsCircle: "comment"
        default: rawValue
        }
    }

    func pushed(by sender: Identity, nudge: Bool, to recipient: Identity = NotifyFixture.me) throws -> Data {
        typealias F = NotifyFixture
        let me = F.me, group = F.circle(F.group), h = F.hex
        switch self {
        case .friendsCirclePost:
            return try F.pushed(F.Post(text: F.postText), kind: kind, scope: F.circle(F.friendsCircle(of: sender.hash)),
                                by: sender, nudge: nudge, to: recipient)
        case .publicLogPost:
            return try F.pushed(F.Post(text: F.postText), kind: kind, scope: F.publicLog(sender), by: sender, nudge: nudge, to: recipient)
        case .groupPost:
            return try F.pushed(F.Post(text: F.postText), kind: kind, scope: group, by: sender, nudge: nudge, to: recipient)
        case .commentOnMyPost:
            return try F.pushed(F.Comment(post: h(F.myPost), text: F.commentText), kind: kind, scope: group,
                                by: sender, nudge: nudge, to: recipient)
        case .commentOnOthersPost:
            return try F.pushed(F.Comment(post: h(F.otherPost), text: F.commentText), kind: kind, scope: group,
                                by: sender, nudge: nudge, to: recipient)
        case .commentInMyFriendsCircle:
            return try F.pushed(F.Comment(post: h(F.otherPost), text: F.commentText), kind: kind,
                                scope: F.circle(F.friendsCircle(of: me.hash)), by: sender, nudge: nudge, to: recipient)
        case .reaction:
            return try F.pushed(F.Reaction(target: h(F.myPost), emoji: "👍"), kind: kind, scope: group,
                                by: sender, nudge: nudge, to: recipient)
        case .retract:
            return try F.pushed(F.Retract(target: h(F.myPost)), kind: kind, scope: group, by: sender, nudge: nudge, to: recipient)
        case .roster:
            return try F.pushed(F.Roster(circle: h(F.group), kind: "group", name: "Hill Street",
                                         members: [h(sender.hash), h(me.hash)], revision: 2),
                                kind: kind, scope: group, by: sender, nudge: nudge, to: recipient)
        case .leave:
            return try F.pushed(F.Leave(circle: h(F.group)), kind: kind, scope: group, by: sender, nudge: nudge, to: recipient)
        case .friendRequest:
            return try F.pushed(F.FriendRequest(to: h(me.hash), note: "hi"), kind: kind, scope: F.direct(sender, me),
                                by: sender, nudge: nudge, to: recipient)
        case .friendAccept, .unfriend:
            return try F.pushed(F.To(to: h(me.hash)), kind: kind, scope: F.direct(sender, me), by: sender, nudge: nudge, to: recipient)
        case .profile:
            return try F.pushed(F.Profile(displayName: "Someone"), kind: kind, scope: F.publicLog(sender),
                                by: sender, nudge: nudge, to: recipient)
        }
    }
}

struct Cell: Sendable, CustomTestStringConvertible {
    var variant: Variant
    var who: Who
    var nudge: Bool
    /// nil = silent.
    var expected: (title: String, body: String)?

    var testDescription: String { "\(variant.rawValue) from \(who.rawValue) \(nudge ? "nudge" : "inline")" }

    /// Every cell of the table above.
    static var all: [Cell] {
        let P = NotifyFixture.postText, C = NotifyFixture.commentText
        var cells: [Cell] = []
        for variant in Variant.allCases {
            for who in Who.allCases {
                for nudge in [false, true] {
                    let name = who.name
                    let post = nudge ? "" : P, comment = nudge ? "" : C
                    let friendly = who == .ada, member = who == .ada || who == .bo
                    let known = who != .cy || !nudge          // (a): a stranger's nudge never decodes
                    let open = who != .dee && known           // blocked: always silent
                    var expected: (String, String)?
                    switch variant {
                    case .friendsCirclePost, .publicLogPost:
                        if open, friendly { expected = ("\(name) posted", post) }
                    case .groupPost:
                        if open, member { expected = ("\(name) posted in Hill Street", post) }
                    case .commentOnMyPost:
                        if open, member, !nudge { expected = ("\(name) commented on your post", comment) }   // (b)
                    case .commentInMyFriendsCircle:
                        if open, friendly { expected = ("\(name) commented on your post", comment) }        // (c)
                    case .friendRequest:
                        if open { expected = ("\(name) sent you a friend request", "") }
                    case .friendAccept:
                        if open { expected = ("\(name) accepted your friend request", "") }
                    case .commentOnOthersPost, .reaction, .retract, .roster, .leave, .unfriend, .profile:
                        expected = nil
                    }
                    cells.append(Cell(variant: variant, who: who, nudge: nudge, expected: expected))
                }
            }
        }
        return cells
    }
}

// MARK: - Tests

@Suite struct NotifyJudgeTests {
    typealias F = NotifyFixture

    @Test(arguments: Cell.all)
    func matrix(_ cell: Cell) throws {
        let raw = try cell.variant.pushed(by: cell.who.identity, nudge: cell.nudge)
        let decision = F.judge(raw) ?? .silent
        if let expected = cell.expected {
            #expect(decision == .banner(title: expected.title, body: expected.body))
        } else {
            #expect(decision == .silent)
        }
    }

    // MARK: No snapshot

    /// A missing or unreadable snapshot: anything that decoded gives "New activity" with no
    /// content, whoever sent it and whatever it is.
    @Test func noSnapshotGivesNewActivityNeverContent() throws {
        for (variant, who) in [(Variant.groupPost, Who.cy), (.reaction, .ada), (.friendRequest, .dee), (.commentOnMyPost, .bo)] {
            let raw = try variant.pushed(by: who.identity, nudge: false)
            #expect(F.judge(raw, snapshot: nil) == .banner(title: "New activity", body: ""), "\(variant) \(who)")
        }
    }

    // MARK: Edges outside the matrix

    @Test func myOwnPacketIsSilent() throws {
        let raw = try F.pushed(F.Post(text: "mine"), kind: "post", scope: F.circle(F.group), by: F.me)
        #expect(F.judge(raw) == .silent)
    }

    @Test func malformedInlineBodiesAreSilent() throws {
        struct Wrong: Codable { var txt: String }
        struct NumberText: Codable { var text: Int }
        let group = F.circle(F.group)
        let cases: [Data] = [
            try F.pushed(Wrong(txt: "no text field"), kind: "post", scope: group, by: F.ada),
            try F.pushed(NumberText(text: 7), kind: "post", scope: group, by: F.ada),
            try F.pushed(F.Comment(post: "abcd", text: "short post id"), kind: "comment", scope: group, by: F.ada),
            try F.pushed(F.Comment(post: F.hex(F.myPost).uppercased(), text: "uppercase"), kind: "comment",
                         scope: group, by: F.ada),
            try F.pushed(F.Comment(post: F.hex(F.myPost), text: "x").post, kind: "comment", scope: group, by: F.ada),
            try F.pushed(F.To(to: F.hex(F.bo.hash)), kind: "friendRequest", scope: F.direct(F.ada, F.me), by: F.ada),
            try F.pushed(F.To(to: F.hex(F.me.hash)), kind: "friendRequest", scope: F.direct(F.ada, F.bo), by: F.ada),
            // Uppercase hex is not a Scope wire (its lowercase twin, an unknown circle, would show).
            try F.pushed(F.Post(text: "bad scope"), kind: "post", scope: "c:" + String(repeating: "AB", count: 16), by: F.ada),
            try F.pushed(F.Post(text: "bad scope"), kind: "post", scope: "x:" + F.hex(F.group), by: F.ada),
            try F.pushed(F.Post(text: "not mine"), kind: "post", scope: F.publicLog(F.bo), by: F.ada),
            try F.pushed(F.Post(text: "direct"), kind: "post", scope: F.direct(F.ada, F.me), by: F.ada),
        ]
        for (index, raw) in cases.enumerated() {
            // Each decodes (the record verifies) and is then refused by the judge.
            #expect(PushedPacket.decode(raw: raw, identity: F.me, snapshot: F.snapshot) != nil, "case \(index)")
            #expect(F.judge(raw) == .silent, "case \(index)")
        }
    }

    /// A post in a group I am not in, or someone else's Friends circle, stays silent even from a friend.
    @Test func circlesIAmNotInOrThatAreNotTheSendersAreSilent() throws {
        var snapshot = F.snapshot
        snapshot.circles[F.hex(F.group)]?.members = [F.ada.hash, F.bo.hash]
        let groupPost = try F.pushed(F.Post(text: "x"), kind: "post", scope: F.circle(F.group), by: F.ada)
        #expect(F.judge(groupPost, snapshot: snapshot) == .silent)
        // Bo's Friends circle, which I am in: only Bo posts there.
        var withBosFriends = F.snapshot
        let bosFriends = F.friendsCircle(of: F.bo.hash)
        withBosFriends.circles[F.hex(bosFriends)] = .init(name: "Friends", kind: .friends,
                                                          members: [F.bo.hash, F.me.hash, F.ada.hash])
        let inBosFriends = try F.pushed(F.Post(text: "x"), kind: "post", scope: F.circle(bosFriends), by: F.ada)
        #expect(F.judge(inBosFriends, snapshot: withBosFriends) == .silent)
    }

    /// A circle the snapshot does not list (a group I have not accepted, left, or never knew):
    /// no banner, even from a friend. The same friend's post in a listed group does banner.
    @Test func unknownCircle() throws {
        let unknown = F.circle(Data(repeating: 0x99, count: 16))
        let fromFriend = try F.pushed(F.Post(text: "hi"), kind: "post", scope: unknown, by: F.ada)
        #expect(F.judge(fromFriend) == .silent)
        let fromStranger = try F.pushed(F.Post(text: "hi"), kind: "post", scope: unknown, by: F.cy)
        #expect(F.judge(fromStranger) == .silent)
    }

    // MARK: 140-character cut

    @Test func bodyAt140IsWholeAndAt141IsCutWithAnEllipsis() throws {
        let exact = String(repeating: "x", count: 140)
        let over = String(repeating: "y", count: 141)
        let rawExact = try F.pushed(F.Post(text: exact), kind: "post", scope: F.circle(F.group), by: F.ada)
        let rawOver = try F.pushed(F.Post(text: over), kind: "post", scope: F.circle(F.group), by: F.ada)
        #expect(F.judge(rawExact) == .banner(title: "Ada posted in Hill Street", body: exact))
        let cut = String(repeating: "y", count: 139) + "…"
        #expect(cut.count == 140)
        #expect(F.judge(rawOver) == .banner(title: "Ada posted in Hill Street", body: cut))
        #expect(NotifyJudge.excerpt(String(repeating: "z", count: 139)).count == 139)
        // A 141-character comment is too big to travel inline (it goes as a nudge), so the judge is
        // handed the record directly here.
        let comment = try F.record(F.Comment(post: F.hex(F.myPost), text: over), kind: "comment",
                                   scope: F.circle(F.group), by: F.bo)
        #expect(NotifyJudge.decide(.inline(recordJSON: comment), snapshot: F.snapshot)
                == .banner(title: "Bo commented on your post", body: cut))
    }

    // MARK: Drift pins against SocialKernel's JSON shapes

    /// Literal record JSON in the shape SocialKernel's `SignedRecord<Body>` encodes (hashes as
    /// lowercase hex, `Data` as base64, `Scope` as its wire, `RecordKind` raw values), with the
    /// body shapes of `PostBody`, `CommentBody`, `FriendRequestBody` and `FriendAcceptBody`.
    /// The judge reads fields without verifying, so id and signature are placeholders. If
    /// SocialKernel renames a field or a kind, the integration test that encodes real SocialKernel
    /// records and compares them with these literals must fail first.
    @Test func judgeReadsSocialKernelRecordJSON() {
        let ada = F.hex(F.ada.hash), me = F.hex(F.me.hash), group = F.hex(F.group), post = F.hex(F.myPost)
        let (low, high) = ada < me ? (ada, me) : (me, ada)
        func json(kind: String, scope: String, body: String) -> SyncPacket {
            .inline(recordJSON: Data("""
            {"author":"\(ada)","authorPublicKey":"AAAA","body":\(body),"id":"\(String(repeating: "0", count: 64))",\
            "issuedAt":1764547200000,"kind":"\(kind)","scope":"\(scope)","signature":"AAAA"}
            """.utf8))
        }
        let s = F.snapshot
        #expect(NotifyJudge.decide(json(kind: "post", scope: "c:\(group)", body: #"{"blobs":[],"text":"Hi"}"#),
                                   snapshot: s) == .banner(title: "Ada posted in Hill Street", body: "Hi"))
        #expect(NotifyJudge.decide(json(kind: "post", scope: "p:\(ada)", body: #"{"blobs":["AQI="],"text":"Hi"}"#),
                                   snapshot: s) == .banner(title: "Ada posted", body: "Hi"))
        #expect(NotifyJudge.decide(json(kind: "comment", scope: "c:\(group)", body: #"{"post":"\#(post)","text":"Yes"}"#),
                                   snapshot: s) == .banner(title: "Ada commented on your post", body: "Yes"))
        #expect(NotifyJudge.decide(json(kind: "friendRequest", scope: "d:\(low):\(high)", body: #"{"note":"","to":"\#(me)"}"#),
                                   snapshot: s) == .banner(title: "Ada sent you a friend request", body: ""))
        #expect(NotifyJudge.decide(json(kind: "friendAccept", scope: "d:\(low):\(high)", body: #"{"to":"\#(me)"}"#),
                                   snapshot: s) == .banner(title: "Ada accepted your friend request", body: ""))
        // A `direct` wire with the parties out of order is not a valid Scope wire.
        #expect(NotifyJudge.decide(json(kind: "friendRequest", scope: "d:\(high):\(low)", body: #"{"note":"","to":"\#(me)"}"#),
                                   snapshot: s) == .silent)
    }

    /// SocialKernel's `FriendsCircle.id(of:)` for owner = 16 x 0x61: the first 16 bytes of
    /// SHA-256("friends" ‖ owner), computed outside Swift (`shasum -a 256`).
    @Test func friendsCircleIDMatchesTheKernelRule() {
        let owner = Data(repeating: 0x61, count: 16)
        #expect(NotifyJudge.friendsCircleID(of: owner).map { String(format: "%02x", $0) }.joined()
                == "5df645dac9fee3f51a6b0764724c71cd")
    }

    /// `RecordKind` raw values the judge switches on, and `CircleKind` raw values the snapshot uses.
    @Test func kindNamesArePinned() {
        #expect(NotifySnapshot.CircleKind.allCases.map(\.rawValue) == ["friends", "group", "personal", "open"])
        let kinds = ["profile", "post", "comment", "reaction", "retract", "friendRequest", "friendAccept",
                     "unfriend", "roster", "leave"]
        #expect(Set(Variant.allCases.map(\.kind)) == Set(kinds))
    }
}

// MARK: - Public groups (Task 7)
//
// Scenario matrix (written before the tests). Same cast as above; I take part in two public
// groups: "Town Square" (large: listed with no members) and "Corner Club" (small: members me,
// Ada, Bo). `threads` holds one post of Cy's I commented on (T). A stranger's nudge never decodes
// (a); a comment nudge names no post (b).
//
// Record (scope)                         | Ada (friend)                   | Bo (co-member, not friend)        | Cy (stranger)                        | Dee (blocked)
// ---------------------------------------|--------------------------------|-----------------------------------|--------------------------------------|--------------
// post (Town Square)                     | "Ada posted in Town Square" P  | silent (not a friend)             | silent (not a friend)                | silent
//                                        |   nudge: same, ""              |   nudge: silent                   |   nudge: silent (a)                  |
// comment on my post (Town Square)       | "Ada commented on your post" C | "Bo commented on your post" C     | "<cy8> commented on your post" C     | silent
// comment on T (Town Square)             | "Ada also commented in Town Square" C | same for Bo                | same for <cy8>                       | silent
// comment on another post (Town Square)  | silent                         | silent                            | silent                               | silent
// any comment nudge (Town Square)        | silent (b)                     | silent (b)                        | silent (a)                           | silent
// post (Corner Club, small)              | "Ada posted in Corner Club" P  | "Bo posted in Corner Club" P      | silent (not a member)                | silent
// comment on my post (Corner Club)       | "Ada commented on your post" C | "Bo commented on your post" C     | silent (not a member, not a friend)  | silent
// comment on T (Corner Club)             | silent (threads only count when large) | silent                    | silent                               | silent
// invite (direct, to me)                 | "Ada invited you to Town Square" | "Bo invited you to Town Square" | "<cy8> invited you to Town Square"   | silent
//                                        |   nudge: "Ada invited you to a group" | nudge: same for Bo         |   nudge: silent (a)                  |
// invite whose id ≠ owner+nonce          | silent                         | silent                            | silent                               | silent
// invite in a direct scope not mine      | silent                         | none: same rule as Ada's          | none: same rule                      | silent
// join, leave, ban (Town Square), groupCard (sender's public log) | silent | silent                       | silent                               | silent
// post in a large public group I am not in | none: the builder lists an open circle only when I take part (builder tests); the judge sees an unknown circle, covered by `unknownCircle`.
//
// Outside the matrix: a version-1 snapshot file loads as nil and gives "New activity".
// Not modelled: who is actually a participant of a large group (the snapshot does not say), so a
// friend's post there banners whether or not they joined; the hub and the real app-group file.

extension NotifyFixture {
    static let townSquare = Data(repeating: 0x54, count: 16)
    static let cornerClub = Data(repeating: 0x43, count: 16)
    static let threadPost = Data(repeating: 0xC3, count: 32)

    struct Join: Codable { var circle: String }                                              // JoinBody
    struct Ban: Codable { var circle: String; var member: String; var lifted: Bool = false } // BanBody
    struct Pointer: Codable { var circle: String; var owner: String; var nonce: String; var name: String } // GroupPointer

    /// A `GroupPointer` for a group owned by `owner`, its id derived as SocialKernel's
    /// `CircleID.derived` (unless `circle` overrides it).
    static func pointer(owner: Identity, name: String, circle: Data? = nil) -> Pointer {
        let nonce = Data(repeating: 0x0E, count: 16)
        let derived = Data(SHA256.hash(data: Data("circle".utf8) + owner.hash + nonce).prefix(16))
        return Pointer(circle: hex(circle ?? derived), owner: hex(owner.hash), nonce: hex(nonce), name: name)
    }

    /// `snapshot` plus the large "Town Square", the small "Corner Club" and one thread.
    static var publicSnapshot: NotifySnapshot {
        var s = snapshot
        s.circles[hex(townSquare)] = .init(name: "Town Square", kind: .open, members: [], large: true)
        s.circles[hex(cornerClub)] = .init(name: "Corner Club", kind: .open, members: [me.hash, ada.hash, bo.hash])
        s.threads = [threadPost]
        return s
    }
}

@Suite struct NotifyJudgePublicGroupTests {
    typealias F = NotifyFixture

    func judge(_ raw: Data) -> NotifyDecision { F.judge(raw, snapshot: F.publicSnapshot) ?? .silent }
    func post(in circle: Data, by who: Who, nudge: Bool = false) throws -> Data {
        try F.pushed(F.Post(text: F.postText), kind: "post", scope: F.circle(circle), by: who.identity, nudge: nudge)
    }
    func comment(on post: Data, in circle: Data, by who: Who, nudge: Bool = false) throws -> Data {
        try F.pushed(F.Comment(post: F.hex(post), text: F.commentText), kind: "comment", scope: F.circle(circle),
                     by: who.identity, nudge: nudge)
    }
    func invite(by who: Who, nudge: Bool = false, pointer: F.Pointer? = nil, scope: String? = nil) throws -> Data {
        try F.pushed(pointer ?? F.pointer(owner: F.ada, name: "Town Square"), kind: "invite",
                     scope: scope ?? F.direct(who.identity, F.me), by: who.identity, nudge: nudge)
    }

    @Test func aFriendsPostInALargeGroupBanners() throws {
        #expect(judge(try post(in: F.townSquare, by: .ada)) == .banner(title: "Ada posted in Town Square", body: F.postText))
        #expect(judge(try post(in: F.townSquare, by: .ada, nudge: true)) == .banner(title: "Ada posted in Town Square", body: ""))
    }

    @Test func aStrangersPostInALargeGroupIsSilent() throws {
        for who in [Who.bo, .cy, .dee] {
            for nudge in [false, true] {
                #expect(judge(try post(in: F.townSquare, by: who, nudge: nudge)) == .silent, "\(who) nudge \(nudge)")
            }
        }
    }

    @Test func aCommentOnMyPostInALargeGroupBanners() throws {
        for who in [Who.ada, .bo, .cy] {
            #expect(judge(try comment(on: F.myPost, in: F.townSquare, by: who))
                    == .banner(title: "\(who.name) commented on your post", body: F.commentText), "\(who)")
        }
        #expect(judge(try comment(on: F.myPost, in: F.townSquare, by: .dee)) == .silent)
    }

    @Test func aCommentOnAThreadIJoinedInALargeGroupBanners() throws {
        for who in [Who.ada, .bo, .cy] {
            #expect(judge(try comment(on: F.threadPost, in: F.townSquare, by: who))
                    == .banner(title: "\(who.name) also commented in Town Square", body: F.commentText), "\(who)")
        }
        #expect(judge(try comment(on: F.threadPost, in: F.townSquare, by: .dee)) == .silent)
    }

    @Test func aCommentOnSomeoneElsesPostInALargeGroupIsSilent() throws {
        for who in Who.allCases {
            #expect(judge(try comment(on: F.otherPost, in: F.townSquare, by: who)) == .silent, "\(who)")
            // A nudge names no post.
            #expect(judge(try comment(on: F.threadPost, in: F.townSquare, by: who, nudge: true)) == .silent, "\(who)")
            #expect(judge(try comment(on: F.myPost, in: F.townSquare, by: who, nudge: true)) == .silent, "\(who)")
        }
    }

    @Test func aSmallPublicGroupNotifiesEveryone() throws {
        for who in [Who.ada, .bo] {
            #expect(judge(try post(in: F.cornerClub, by: who))
                    == .banner(title: "\(who.name) posted in Corner Club", body: F.postText), "\(who)")
            #expect(judge(try comment(on: F.myPost, in: F.cornerClub, by: who))
                    == .banner(title: "\(who.name) commented on your post", body: F.commentText), "\(who)")
            // Threads count only in a large group.
            #expect(judge(try comment(on: F.threadPost, in: F.cornerClub, by: who)) == .silent, "\(who)")
        }
        // Not a member and not a friend; blocked.
        #expect(judge(try post(in: F.cornerClub, by: .cy)) == .silent)
        #expect(judge(try comment(on: F.myPost, in: F.cornerClub, by: .cy)) == .silent)
        #expect(judge(try post(in: F.cornerClub, by: .dee)) == .silent)
    }

    @Test func anInviteBanners() throws {
        for who in [Who.ada, .bo, .cy] {
            #expect(judge(try invite(by: who)) == .banner(title: "\(who.name) invited you to Town Square", body: ""), "\(who)")
        }
        for who in [Who.ada, .bo] {
            #expect(judge(try invite(by: who, nudge: true)) == .banner(title: "\(who.name) invited you to a group", body: ""),
                    "\(who)")
        }
    }

    @Test func anInviteFromABlockedPersonIsSilent() throws {
        #expect(judge(try invite(by: .dee)) == .silent)
        #expect(judge(try invite(by: .dee, nudge: true)) == .silent)
    }

    /// An invitation whose id does not match its owner and nonce, with a blank name, or in a
    /// direct scope that is not between the sender and me, is never shown.
    @Test func aMalformedInviteIsSilent() throws {
        let forged = F.pointer(owner: F.ada, name: "Town Square", circle: F.townSquare)
        #expect(judge(try invite(by: .ada, pointer: forged)) == .silent)
        #expect(judge(try invite(by: .ada, pointer: F.pointer(owner: F.ada, name: "  "))) == .silent)
        #expect(judge(try invite(by: .ada, scope: F.direct(F.ada, F.bo))) == .silent)
    }

    @Test func joinsLeavesBansAndCardsAreSilent() throws {
        let square = F.circle(F.townSquare), h = F.hex
        for nudge in [false, true] {
            let raws = [
                try F.pushed(F.Join(circle: h(F.townSquare)), kind: "join", scope: square, by: F.ada, nudge: nudge),
                try F.pushed(F.Leave(circle: h(F.townSquare)), kind: "leave", scope: square, by: F.ada, nudge: nudge),
                try F.pushed(F.Ban(circle: h(F.townSquare), member: h(F.cy.hash)), kind: "ban", scope: square,
                             by: F.ada, nudge: nudge),
                try F.pushed(F.pointer(owner: F.ada, name: "Town Square"), kind: "groupCard", scope: F.publicLog(F.ada),
                             by: F.ada, nudge: nudge),
            ]
            for (index, raw) in raws.enumerated() {
                #expect(F.judge(raw, snapshot: F.publicSnapshot) == .silent, "case \(index) nudge \(nudge)")
            }
        }
    }

    /// A snapshot file the previous app version wrote (version 1, no `large`, no `threads`) is
    /// ignored, as an unreadable one is: every packet gives the "New activity" fallback.
    @Test func aVersionOneSnapshotFallsBack() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "social-notify-\(UUID().uuidString)", directoryHint: .isDirectory)
        let store = NotifySnapshotStore(directory: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let me = F.me.hash.base64EncodedString(), ada = F.ada.hash.base64EncodedString()
        let v1 = """
        {"blocked":[],"circles":{"\(F.hex(F.group))":{"kind":"group","members":["\(me)","\(ada)"],"name":"Hill Street"}},\
        "friends":["\(ada)"],"keys":{},"me":"\(me)","myPosts":[],"names":{"\(F.hex(F.ada.hash))":"Ada"},"version":1}
        """
        try Data(v1.utf8).write(to: store.url)
        let loaded = store.load()
        #expect(loaded == nil)
        // A friend's group post that a current snapshot would name gives the content-free fallback.
        let raw = try post(in: F.group, by: .ada)
        #expect(F.judge(raw, snapshot: loaded) == NotifyJudge.fallback)
        #expect(F.judge(raw, snapshot: F.publicSnapshot) == .banner(title: "Ada posted in Hill Street", body: F.postText))
    }
}

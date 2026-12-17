import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
@testable import SocialNotify
@testable import SocialFeatures

/// The notification snapshot the app writes for the extension: the builder's rules, the app writing
/// it on each kind of change, and (the push lane's request) real SocialKernel records judged by
/// SocialNotify's `NotifyJudge` against it.
@MainActor
@Suite(.serialized) struct NotifySnapshotTests {
    // MARK: - The app writes it on every kind of change

    @Test func eachKindOfChangeProducesTheExpectedSnapshot() async throws {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")

        // Launch: me, nothing else yet.
        let launched = try #require(ada.snapshot)
        #expect(launched.me == ada.me.bytes)
        #expect(launched.friends.isEmpty && launched.circles.isEmpty && launched.keys.isEmpty)

        // A pending request: no friend yet, and no name (Bob's profile travels to friends only;
        // the extension shows his short id). The builder test below covers a known requester.
        bob.scanCode(of: ada)
        await world.settle()
        #expect(ada.snapshot?.names[bob.me.hex] == nil)
        #expect(ada.snapshot?.friends.isEmpty == true)

        // Friends: the friend, both Friends circles, their name and key.
        ada.acceptRequest(from: bob)
        await world.settle()
        var snapshot = try #require(ada.snapshot)
        #expect(snapshot.friends == [bob.me.bytes])
        #expect(snapshot.names[bob.me.hex] == "Bob")
        #expect(snapshot.keys[bob.me.hex] == bob.signer.publicKey)
        let mine = try #require(snapshot.circles[FriendsCircle.id(of: ada.me).hex])
        #expect(mine.kind == .friends)
        #expect(Set(mine.members) == [ada.me.bytes, bob.me.bytes])
        #expect(snapshot.circles[FriendsCircle.id(of: bob.me).hex]?.kind == .friends)

        // My post.
        let post = ada.post("Hello")
        await world.settle()
        #expect(ada.snapshot?.myPosts.first == post.bytes)

        // A name change.
        bob.store.send(.meProfile(.editTapped))
        bob.store.send(.meProfile(.binding(.set(\.draftName, "Robert"))))
        bob.store.send(.meProfile(.saveTapped))
        await world.settle()
        #expect(ada.snapshot?.names[bob.me.hex] == "Robert")

        // A group Cal adds me to: left out while pending, in once accepted, with Cal's key as a
        // co-member though Cal is not my friend.
        await world.befriend(cal, ada)
        await world.befriend(cal, bob)
        bob.unfriend(ada)
        await world.settle()
        let group = cal.createGroup("Hill Street", with: [ada, bob])
        await world.settle()
        snapshot = try #require(ada.snapshot)
        #expect(snapshot.circles[group.hex] == nil)
        ada.acceptGroup(group)
        await world.settle()
        snapshot = try #require(ada.snapshot)
        let info = try #require(snapshot.circles[group.hex])
        #expect(info.kind == .group)
        #expect(info.name == "Hill Street")
        #expect(Set(info.members) == [ada.me, bob.me, cal.me].map(\.bytes).reduce(into: Set<Data>()) { $0.insert($1) })
        // Bob is no longer my friend, but a co-member: his name and key stay.
        #expect(!snapshot.friends.contains(bob.me.bytes))
        #expect(snapshot.names[bob.me.hex] == "Robert")
        #expect(snapshot.keys[bob.me.hex] == bob.signer.publicKey)
        // Bob's Friends roster no longer lists me: it is kept (newest roster I hold) but I am not in it.
        #expect(snapshot.circles[FriendsCircle.id(of: bob.me).hex]?.members.contains(ada.me.bytes) == false)

        // Unchanged state writes nothing new.
        let count = ada.snapshots.value.count
        await world.settle()
        #expect(ada.snapshots.value.count == count)
    }

    // MARK: - The builder's rules

    @Test func pendingAndLeftGroupsAndDissolvedCirclesAreLeftOut() throws {
        let me = Signer.ephemeral(), ada = Signer.ephemeral()
        var book = CircleBook()
        var ids: [CircleID] = []
        for revisionMembers in [[me.identity, ada.identity], [me.identity, ada.identity], [me.identity, ada.identity]] {
            let (id, nonce) = CircleID.mint(owner: ada.identity)
            book.apply(try ada.sign(RosterBody(circle: id, kind: .group, name: "g", members: revisionMembers, revision: 1,
                                               nonce: nonce),
                                    kind: .roster, scope: .circle(id), issuedAt: 1))
            ids.append(id)
        }
        let (dead, deadNonce) = CircleID.mint(owner: ada.identity)
        book.apply(try ada.sign(RosterBody(circle: dead, kind: .group, name: "d", members: [], revision: 1, nonce: deadNonce),
                                kind: .roster, scope: .circle(dead), issuedAt: 1))
        let snapshot = NotifySnapshotBuilder.build(
            me: me.identity, friends: [], blocked: [], requesters: [], people: People(), book: book,
            hidden: [ids[0], ids[1]], myPosts: [], keys: [ada.identity: ada.publicKey])
        #expect(Set(snapshot.circles.keys) == [ids[2].hex])
        #expect(snapshot.keys == [ada.identity.hex: ada.publicKey])
        #expect(snapshot.blocked.isEmpty)
    }

    @Test func myPostsAreTheNewestTwoHundred() {
        let posts = (0..<250).map { RecordID(unchecked: Data(repeating: UInt8($0 % 256), count: 31) + [UInt8($0 / 256)]) }
        let snapshot = NotifySnapshotBuilder.build(
            me: IdentityHash(unchecked: Data(count: 16)), friends: [], blocked: [], requesters: [], people: People(),
            book: CircleBook(), hidden: [], myPosts: posts, keys: [:])
        #expect(snapshot.myPosts == posts.prefix(200).map(\.bytes))
    }

    @Test func namesAreForFriendsCircleMembersAndRequestersWithAValidProfile() throws {
        let me = Signer.ephemeral(), friend = Signer.ephemeral(), member = Signer.ephemeral()
        let requester = Signer.ephemeral(), stranger = Signer.ephemeral()
        var people = People()
        for (signer, name) in [(me, "Me"), (friend, "Fay"), (member, "Mo"), (requester, "Rae"), (stranger, "Sid")] {
            people.add([try #require(RecordEnvelope(try signer.sign(ProfileBody(displayName: name), kind: .profile,
                                                                    scope: .publicLog(signer.identity), issuedAt: 1)))])
        }
        let (id, nonce) = CircleID.mint(owner: member.identity)
        var book = CircleBook()
        book.apply(try member.sign(RosterBody(circle: id, kind: .group, name: "g", members: [member.identity, me.identity],
                                              revision: 1, nonce: nonce),
                                   kind: .roster, scope: .circle(id), issuedAt: 1))
        let snapshot = NotifySnapshotBuilder.build(
            me: me.identity, friends: [friend.identity], blocked: [], requesters: [requester.identity], people: people, book: book,
            hidden: [], myPosts: [], keys: [:])
        #expect(snapshot.names == [friend.identity.hex: "Fay", member.identity.hex: "Mo", requester.identity.hex: "Rae"])
    }

    @Test func keysAreOnlyForFriendsAndCoMembers() {
        let me = IdentityHash(unchecked: Data(repeating: 1, count: 16))
        let friend = IdentityHash(unchecked: Data(repeating: 2, count: 16))
        let stranger = IdentityHash(unchecked: Data(repeating: 3, count: 16))
        let snapshot = NotifySnapshotBuilder.build(
            me: me, friends: [friend], blocked: [], requesters: [stranger], people: People(), book: CircleBook(), hidden: [],
            myPosts: [], keys: [friend: Data([1]), stranger: Data([2]), me: Data([3])])
        #expect(snapshot.keys == [friend.hex: Data([1])])
    }

    /// Blocking lane: a blocked person is listed in `blocked` and gets no name and no key, whether
    /// they are a friend, a co-member or a requester; everyone else keeps theirs.
    @Test func blockedPeopleAreListedWithNoNameAndNoKey() throws {
        let me = Signer.ephemeral(), friend = Signer.ephemeral(), member = Signer.ephemeral()
        let requester = Signer.ephemeral(), other = Signer.ephemeral()
        var people = People()
        for (signer, name) in [(friend, "Fay"), (member, "Mo"), (requester, "Rae"), (other, "Oz")] {
            people.add([try #require(RecordEnvelope(try signer.sign(ProfileBody(displayName: name), kind: .profile,
                                                                    scope: .publicLog(signer.identity), issuedAt: 1)))])
        }
        let (id, nonce) = CircleID.mint(owner: other.identity)
        var book = CircleBook()
        book.apply(try other.sign(RosterBody(circle: id, kind: .group, name: "g",
                                             members: [other.identity, me.identity, member.identity], revision: 1,
                                             nonce: nonce),
                                  kind: .roster, scope: .circle(id), issuedAt: 1))
        let keys = [friend.identity: friend.publicKey, member.identity: member.publicKey, other.identity: other.publicKey]
        let snapshot = NotifySnapshotBuilder.build(
            me: me.identity, friends: [friend.identity], blocked: [friend.identity, member.identity, requester.identity],
            requesters: [requester.identity], people: people, book: book, hidden: [], myPosts: [], keys: keys)
        #expect(Set(snapshot.blocked) == Set([friend, member, requester].map(\.identity.bytes)))
        #expect(snapshot.names == [other.identity.hex: "Oz"])
        #expect(snapshot.keys == [other.identity.hex: other.publicKey])
    }

    // MARK: - Real records judged by NotifyJudge (the push lane's cross-module check)

    @Test func circleKindRawValuesMatch() {
        #expect(NotifySnapshot.CircleKind.allCases.map(\.rawValue) == CircleKind.allCases.map(\.rawValue))
    }

    // MARK: - Public groups (Task 7)

    @Test func aGroupOfSixtyFourListsItsMembers() throws {
        let fixture = try OpenCircleFixture(participants: 64)
        let snapshot = fixture.build()
        let info = try #require(snapshot.circles[fixture.id.hex])
        #expect(info.kind == .open)
        #expect(info.name == "Town Square")
        #expect(!info.large)
        #expect(info.members.count == 64)
        #expect(Set(info.members) == Set(fixture.book.participants(of: fixture.id).map(\.bytes)))
        // Small: every participant is a co-member, so their keys are carried.
        #expect(snapshot.keys[fixture.owner.identity.hex] == fixture.owner.publicKey)
    }

    @Test func oneOfSixtyFiveIsMarkedLargeWithNoMembers() throws {
        let fixture = try OpenCircleFixture(participants: 65)
        let snapshot = fixture.build()
        let info = try #require(snapshot.circles[fixture.id.hex])
        #expect(info.kind == .open)
        #expect(info.large)
        #expect(info.members.isEmpty)
        // Large: participants are neither named nor keyed (there may be 100,000 of them).
        #expect(snapshot.keys.isEmpty)
        #expect(snapshot.names.isEmpty)
    }

    /// The large decision follows `\.spreadLimits` when no limits are passed (as AppFeature calls it).
    @Test func largeFollowsTheSpreadLimitsDependency() throws {
        let fixture = try OpenCircleFixture(participants: 3)
        #expect(fixture.build().circles[fixture.id.hex]?.large == false)
        let shrunk = withDependencies { $0.spreadLimits.largeAbove = 2 } operation: { fixture.build() }
        #expect(shrunk.circles[fixture.id.hex]?.large == true)
    }

    /// A public group I have not joined (only its charter is held) is not listed.
    @Test func aPublicGroupIAmNotInIsLeftOut() throws {
        let fixture = try OpenCircleFixture(participants: 3, meJoins: false)
        #expect(fixture.build().circles[fixture.id.hex] == nil)
    }

    @Test func threadsHoldThePostsICommentedOn() {
        let me = IdentityHash(unchecked: Data(repeating: 1, count: 16))
        let ada = IdentityHash(unchecked: Data(repeating: 2, count: 16))
        func id(_ byte: UInt8) -> RecordID { RecordID(unchecked: Data(repeating: byte, count: 32)) }
        func comment(_ byte: UInt8, by author: IdentityHash, at time: UInt64) -> FeedComment {
            FeedComment(id: id(byte), author: author, text: "c", time: time)
        }
        let scope = SocialKernel.Scope.circle(CircleID(unchecked: Data(repeating: 9, count: 16)))
        let items = [
            FeedItem(id: id(0xA0), author: ada, scope: scope, text: "a", sortTime: 9,
                     comments: [comment(0xA1, by: me, at: 5), comment(0xA2, by: ada, at: 6)]),
            FeedItem(id: id(0xB0), author: ada, scope: scope, text: "b", sortTime: 8,
                     comments: [comment(0xB1, by: ada, at: 7)]),
            FeedItem(id: id(0xC0), author: ada, scope: scope, text: "c", sortTime: 1,
                     comments: [comment(0xC1, by: me, at: 2), comment(0xC2, by: me, at: 8)]),
            FeedItem(id: id(0xD0), author: ada, scope: scope, text: "d", sortTime: 7),
        ]
        let snapshot = NotifySnapshotBuilder.build(
            me: me, friends: [], blocked: [], requesters: [], people: People(), book: CircleBook(), hidden: [],
            myPosts: [], keys: [:], feedItems: items)
        // By my newest comment on each: C (8), then A (5). B and D have none of mine.
        #expect(snapshot.threads == [id(0xC0).bytes, id(0xA0).bytes])
        // Not given the feed (the default): no threads.
        #expect(NotifySnapshotBuilder.build(
            me: me, friends: [], blocked: [], requesters: [], people: People(), book: CircleBook(), hidden: [],
            myPosts: [], keys: [:]).threads.isEmpty)
    }

    @Test func threadsAreCappedAtFiveHundred() {
        let me = IdentityHash(unchecked: Data(repeating: 1, count: 16))
        let scope = SocialKernel.Scope.circle(CircleID(unchecked: Data(repeating: 9, count: 16)))
        func id(_ n: Int) -> RecordID { RecordID(unchecked: Data(repeating: UInt8(n % 256), count: 31) + [UInt8(n / 256)]) }
        let items = (0..<600).map { n in
            FeedItem(id: id(n), author: me, scope: scope, text: "p", sortTime: 1,
                     comments: [FeedComment(id: id(1000 + n), author: me, text: "c", time: UInt64(n))])
        }
        let snapshot = NotifySnapshotBuilder.build(
            me: me, friends: [], blocked: [], requesters: [], people: People(), book: CircleBook(), hidden: [],
            myPosts: [], keys: [:], feedItems: items)
        #expect(NotifySnapshotBuilder.threadsLimit == 500)
        #expect(snapshot.threads == (100..<600).reversed().map { id($0).bytes })
    }

    /// Real SocialKernel records in a large public group, judged against a builder snapshot: the
    /// cross-module pin for the `open` kind, `large`, `threads` and the `GroupPointer` invite body.
    @Test func realPublicGroupRecordsGiveTheExpectedBanners() throws {
        let fixture = try OpenCircleFixture(participants: 65)
        let me = fixture.me, friend = fixture.joiners[1], stranger = fixture.joiners[2]
        func sign<B: Codable & Equatable & Sendable>(_ signer: Signer, _ body: B, _ kind: RecordKind,
                                                     _ scope: SocialKernel.Scope) throws -> Data {
            try #require(RecordEnvelope(try signer.sign(body, kind: kind, scope: scope, issuedAt: 1_800_000_000_000))).bytes
        }
        let square = SocialKernel.Scope.circle(fixture.id)
        let myPost = try #require(RecordEnvelope(try me.sign(PostBody(text: "Mine"), kind: .post, scope: square,
                                                             issuedAt: 1_800_000_000_000)))
        let theirPost = try #require(RecordEnvelope(try stranger.sign(PostBody(text: "Theirs"), kind: .post, scope: square,
                                                                      issuedAt: 1_800_000_000_000)))
        let feed = [FeedItem(id: theirPost.id, author: stranger.identity, scope: square, text: "Theirs", sortTime: 1,
                             comments: [FeedComment(id: myPost.id, author: me.identity, text: "Me too", time: 2)])]
        var people = People()
        for (signer, name) in [(friend, "Fay"), (stranger, "Sid")] {
            people.add([try #require(RecordEnvelope(try signer.sign(ProfileBody(displayName: name), kind: .profile,
                                                                    scope: .publicLog(signer.identity), issuedAt: 1)))])
        }
        let snapshot = fixture.build(friends: [friend.identity], people: people, myPosts: [myPost.id], feedItems: feed,
                                     keys: [friend.identity: friend.publicKey])
        func decide(_ json: Data) -> NotifyDecision { NotifyJudge.decide(.inline(recordJSON: json), snapshot: snapshot) }
        let sid = String(stranger.identity.hex.prefix(8))

        #expect(decide(try sign(friend, PostBody(text: "Hello square"), .post, square))
                == .banner(title: "Fay posted in Town Square", body: "Hello square"))
        #expect(decide(try sign(stranger, PostBody(text: "Hello square"), .post, square)) == .silent)
        #expect(decide(try sign(stranger, CommentBody(post: myPost.id, text: "Nice"), .comment, square))
                == .banner(title: "\(sid) commented on your post", body: "Nice"))
        #expect(decide(try sign(friend, CommentBody(post: theirPost.id, text: "Same"), .comment, square))
                == .banner(title: "Fay also commented in Town Square", body: "Same"))
        #expect(decide(try sign(friend, JoinBody(circle: fixture.id), .join, square)) == .silent)
        let pointer = GroupPointer(circle: fixture.id, owner: fixture.owner.identity, nonce: fixture.nonce, name: "Town Square")
        #expect(pointer.isValid)
        #expect(decide(try sign(stranger, pointer, .invite, .direct(me.identity, stranger.identity)))
                == .banner(title: "\(sid) invited you to Town Square", body: ""))
        #expect(decide(try sign(stranger, pointer, .groupCard, .publicLog(stranger.identity))) == .silent)
    }

    @Test(arguments: notifyJudgeCases)
    func realRecordsGiveTheExpectedBanner(_ row: NotifyJudgeCase) throws {
        try judge(row)
    }
}

/// A public group "Town Square" with `participants` participants: its owner plus `participants - 1`
/// people who signed a `join`, of whom `joiners[0]` is me (unless `meJoins` is false, when I hold
/// only the charter and joins).
struct OpenCircleFixture {
    let owner: Signer
    let me: Signer
    let joiners: [Signer]
    let id: CircleID
    let nonce: CircleNonce
    let book: CircleBook

    init(participants: Int, meJoins: Bool = true) throws {
        let owner = Signer.ephemeral(), me = Signer.ephemeral()
        let others = (0..<(participants - 1 - (meJoins ? 1 : 0))).map { _ in Signer.ephemeral() }
        let joiners = meJoins ? [me] + others : others
        let (id, nonce) = CircleID.mint(owner: owner.identity)
        var book = CircleBook()
        book.apply(try owner.sign(RosterBody(circle: id, kind: .open, name: "Town Square", members: [owner.identity],
                                             revision: 1, nonce: nonce),
                                  kind: .roster, scope: .circle(id), issuedAt: 1))
        for joiner in joiners {
            let join = try #require(RecordEnvelope(try joiner.sign(JoinBody(circle: id), kind: .join, scope: .circle(id),
                                                                   issuedAt: 2)))
            book.applyMembership(join)
        }
        #expect(book.participants(of: id).count == participants)
        self.owner = owner
        self.me = me
        self.joiners = joiners
        self.id = id
        self.nonce = nonce
        self.book = book
    }

    func build(friends: Set<IdentityHash> = [], people: People = People(), myPosts: [RecordID] = [],
               feedItems: [FeedItem] = [], keys: [IdentityHash: Data]? = nil) -> NotifySnapshot {
        NotifySnapshotBuilder.build(
            me: me.identity, friends: friends, blocked: [], requesters: [], people: people, book: book, hidden: [],
            myPosts: myPosts, keys: keys ?? [owner.identity: owner.publicKey], feedItems: feedItems)
    }
}

struct NotifyJudgeCase: Sendable, CustomTestStringConvertible {
    let label: String
    let expected: NotifyDecision
    var testDescription: String { label }
}

let notifyJudgeCases: [NotifyJudgeCase] = [
        NotifyJudgeCase(label: "friend's post to their Friends circle", expected: .banner(title: "Bob posted", body: "Hello friends")),
        NotifyJudgeCase(label: "friend's public post", expected: .banner(title: "Bob posted", body: "Hello world")),
        NotifyJudgeCase(label: "co-member's post in a group", expected: .banner(title: "Cal posted in Hill Street", body: "Hello street")),
        NotifyJudgeCase(label: "friend's comment on my post", expected: .banner(title: "Bob commented on your post", body: "Nice")),
        NotifyJudgeCase(label: "co-member's comment on my group post", expected: .banner(title: "Cal commented on your post", body: "Agreed")),
        NotifyJudgeCase(label: "friend request", expected: .banner(title: "Dan sent you a friend request", body: "")),
        NotifyJudgeCase(label: "friend accept", expected: .banner(title: "Bob accepted your friend request", body: "")),
        NotifyJudgeCase(label: "reaction", expected: .silent),
        NotifyJudgeCase(label: "roster", expected: .silent),
        NotifyJudgeCase(label: "leave", expected: .silent),
        NotifyJudgeCase(label: "retract", expected: .silent),
        NotifyJudgeCase(label: "unfriend", expected: .silent),
        NotifyJudgeCase(label: "profile", expected: .silent),
        NotifyJudgeCase(label: "post in a group pending my Accept", expected: .silent),
        NotifyJudgeCase(label: "stranger's public post", expected: .silent),
]

@Suite struct NotifyJudgePendingGroups {
    /// A pending group is left out of `circles`, and `NotifyJudge` gives no banner for a circle
    /// the snapshot does not list, so even a FRIEND's post there stays silent until I accept.
    @Test func aFriendsPostInAGroupPendingMyAcceptIsSilent() throws {
        let me = Signer.ephemeral(), bob = Signer.ephemeral()
        let (pending, nonce) = CircleID.mint(owner: bob.identity)
        var book = CircleBook()
        book.apply(try bob.sign(RosterBody(circle: pending, kind: .group, name: "Pending",
                                           members: [bob.identity, me.identity], revision: 1, nonce: nonce),
                                kind: .roster, scope: .circle(pending), issuedAt: 1))
        let snapshot = NotifySnapshotBuilder.build(
            me: me.identity, friends: [bob.identity], blocked: [], requesters: [], people: People(), book: book,
            hidden: [pending], myPosts: [], keys: [:])
        #expect(snapshot.circles[pending.hex] == nil)
        let post = try #require(RecordEnvelope(try bob.sign(PostBody(text: "Hi"), kind: .post, scope: .circle(pending),
                                                            issuedAt: 1_800_000_000_000)))
        #expect(NotifyJudge.decide(.inline(recordJSON: post.bytes), snapshot: snapshot) == .silent)
    }

}

/// Signs the record `row` names with real SocialKernel types and judges it inline against a
/// snapshot built by `NotifySnapshotBuilder` from a real `CircleBook` and `People`.
func judge(_ row: NotifyJudgeCase) throws {
        let me = Signer.ephemeral(), bob = Signer.ephemeral(), cal = Signer.ephemeral(), dan = Signer.ephemeral()
        func sign<B: Codable & Equatable & Sendable>(_ signer: Signer, _ body: B, _ kind: RecordKind,
                                                     _ scope: SocialKernel.Scope) throws -> RecordEnvelope {
            try #require(RecordEnvelope(try signer.sign(body, kind: kind, scope: scope, issuedAt: 1_800_000_000_000)))
        }
        let (group, nonce) = CircleID.mint(owner: me.identity)
        let (pending, pendingNonce) = CircleID.mint(owner: cal.identity)
        var book = CircleBook()
        book.apply(try me.sign(RosterBody(circle: FriendsCircle.id(of: me.identity), kind: .friends, name: "Friends",
                                          members: [me.identity, bob.identity], revision: 1),
                               kind: .roster, scope: .circle(FriendsCircle.id(of: me.identity)), issuedAt: 1))
        book.apply(try bob.sign(RosterBody(circle: FriendsCircle.id(of: bob.identity), kind: .friends, name: "Friends",
                                           members: [bob.identity, me.identity], revision: 1),
                                kind: .roster, scope: .circle(FriendsCircle.id(of: bob.identity)), issuedAt: 1))
        book.apply(try me.sign(RosterBody(circle: group, kind: .group, name: "Hill Street",
                                          members: [me.identity, bob.identity, cal.identity], revision: 1, nonce: nonce),
                               kind: .roster, scope: .circle(group), issuedAt: 1))
        book.apply(try cal.sign(RosterBody(circle: pending, kind: .group, name: "Pending",
                                           members: [cal.identity, me.identity], revision: 1, nonce: pendingNonce),
                                kind: .roster, scope: .circle(pending), issuedAt: 1))
        var people = People()
        for (signer, name) in [(bob, "Bob"), (cal, "Cal"), (dan, "Dan")] {
            people.add([try sign(signer, ProfileBody(displayName: name), .profile, .publicLog(signer.identity))])
        }
        let myFriendsPost = try sign(me, PostBody(text: "Mine"), .post, .circle(FriendsCircle.id(of: me.identity)))
        let myGroupPost = try sign(me, PostBody(text: "Mine in the group"), .post, .circle(group))
        let snapshot = NotifySnapshotBuilder.build(
            me: me.identity, friends: [bob.identity], blocked: [], requesters: [dan.identity], people: people, book: book,
            hidden: [pending], myPosts: [myGroupPost.id, myFriendsPost.id],
            keys: [bob.identity: bob.publicKey, cal.identity: cal.publicKey])

        let bobsFriends = SocialKernel.Scope.circle(FriendsCircle.id(of: bob.identity))
        let myFriends = SocialKernel.Scope.circle(FriendsCircle.id(of: me.identity))
        let direct = SocialKernel.Scope.direct(me.identity, bob.identity)
        let record: RecordEnvelope = switch row.label {
        case "friend's post to their Friends circle": try sign(bob, PostBody(text: "Hello friends"), .post, bobsFriends)
        case "friend's public post": try sign(bob, PostBody(text: "Hello world"), .post, .publicLog(bob.identity))
        case "co-member's post in a group": try sign(cal, PostBody(text: "Hello street"), .post, .circle(group))
        case "friend's comment on my post":
            try sign(bob, CommentBody(post: myFriendsPost.id, text: "Nice"), .comment, myFriends)
        case "co-member's comment on my group post":
            try sign(cal, CommentBody(post: myGroupPost.id, text: "Agreed"), .comment, .circle(group))
        case "friend request":
            try sign(dan, FriendRequestBody(to: me.identity), .friendRequest, .direct(me.identity, dan.identity))
        case "friend accept": try sign(bob, FriendAcceptBody(to: me.identity), .friendAccept, direct)
        case "reaction": try sign(bob, ReactionBody(target: myFriendsPost.id, emoji: "👍"), .reaction, myFriends)
        case "roster":
            try sign(bob, RosterBody(circle: FriendsCircle.id(of: bob.identity), kind: .friends, name: "Friends",
                                     members: [bob.identity, me.identity], revision: 2), .roster, bobsFriends)
        case "leave": try sign(cal, LeaveBody(circle: group), .leave, .circle(group))
        case "retract": try sign(bob, RetractBody(target: myFriendsPost.id), .retract, myFriends)
        case "unfriend": try sign(bob, UnfriendBody(to: me.identity), .unfriend, direct)
        case "profile": try sign(bob, ProfileBody(displayName: "Bobby"), .profile, .publicLog(bob.identity))
        case "post in a group pending my Accept": try sign(cal, PostBody(text: "Hi"), .post, .circle(pending))
        default: try sign(dan, PostBody(text: "Hi"), .post, .publicLog(dan.identity))
        }
        #expect(NotifyJudge.decide(.inline(recordJSON: record.bytes), snapshot: snapshot) == row.expected)
}

// MARK: - Events

/// The snapshot's `going` list, built from hand-made `FeedItem`s (not the fold), and real
/// SocialKernel event records judged against it. Times: S = Sat 19 Dec 2026 22:00 UTC.
@Suite struct EventNotifySnapshotTests {
    static let start: UInt64 = 1_797_717_600
    static let tokyo: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        return calendar
    }()
    static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()
    static let me = IdentityHash(unchecked: Data(repeating: 0x0A, count: 16))
    static let ada = IdentityHash(unchecked: Data(repeating: 0xAD, count: 16))
    static let bob = IdentityHash(unchecked: Data(repeating: 0xB0, count: 16))

    static func item(_ byte: UInt8, by author: IdentityHash = ada, title: String = "Potluck", start: UInt64 = start,
                     end: UInt64? = nil, cancelled: Bool = false, answer: RSVPBody.Answer = .going) -> FeedItem {
        FeedItem(id: RecordID(unchecked: Data(repeating: byte, count: 32)), author: author, scope: .publicLog(author),
                 text: "", sortTime: start,
                 event: FeedEvent(details: EventDetails(title: title, start: start, end: end), cancelled: cancelled,
                                  myAnswer: answer))
    }

    static func build(_ items: [FeedItem], now: UInt64? = nil, calendar: Calendar? = utc) -> NotifySnapshot {
        NotifySnapshotBuilder.build(
            me: me, friends: [], blocked: [], requesters: [], people: People(), book: CircleBook(), hidden: [],
            myPosts: [], keys: [:], feedItems: items, limits: SpreadLimits(),
            now: now.map { Date(timeIntervalSince1970: TimeInterval($0)) }, calendar: calendar)
    }

    /// Cancelled events stay listed until they are over, so a cancellation the app took in over the
    /// mesh before its push arrived still banners (the rebuilt snapshot keeps the event).
    @Test func goingListsEventsIAmGoingToThatAreNotOverCancelledOrNot() {
        let now = Self.start - 3_600
        let ahead = Self.item(0x01, title: "Potluck")
        let underWay = Self.item(0x02, by: Self.bob, title: "Walk", start: now - 60, end: now + 1)
        let cancelled = Self.item(0x03, title: "Picnic", cancelled: true)
        let items = [
            ahead, underWay, cancelled,
            Self.item(0x09, start: now - 60, end: now, cancelled: true),   // cancelled and over
            Self.item(0x04, answer: .cantGo),
            Self.item(0x05, answer: .none),
            Self.item(0x06, start: now - 60, end: now),              // over exactly now
            Self.item(0x07, start: now - 60, end: now - 1),          // over
            FeedItem(id: RecordID(unchecked: Data(repeating: 0x08, count: 32)), author: Self.ada,
                     scope: .publicLog(Self.ada), text: "Just a post", sortTime: Self.start),
        ]
        let snapshot = Self.build(items, now: now)
        #expect(snapshot.going == [
            ahead.id.hex: .init(host: Self.ada.bytes, title: "Potluck"),
            underWay.id.hex: .init(host: Self.bob.bytes, title: "Walk"),
            cancelled.id.hex: .init(host: Self.ada.bytes, title: "Picnic"),
        ])
    }

    @Test func goingIsNilWhenIAmGoingToNothing() {
        #expect(Self.build([Self.item(0x01, answer: .cantGo)], now: Self.start).going == nil)
        #expect(Self.build([], now: Self.start).going == nil)
    }

    /// With no end, an event is over at midnight in my calendar: in Tokyo (UTC+9) an event at
    /// 23:30 is over 30 minutes later, while in UTC the same moment is mid-afternoon.
    @Test func withNoEndItIsOverAtMidnightInMyCalendar() {
        let tokyoMidnight: UInt64 = 1_797_692_400          // 2026-12-19 15:00 UTC = 20 Dec 00:00 Tokyo
        let utcMidnight: UInt64 = 1_797_724_800            // 2026-12-20 00:00 UTC
        let late = Self.item(0x01, start: tokyoMidnight - 1_800)
        func listed(_ now: UInt64, _ calendar: Calendar) -> Bool {
            Self.build([late], now: now, calendar: calendar).going?[late.id.hex] != nil
        }
        #expect(listed(tokyoMidnight - 1, Self.tokyo))
        #expect(!listed(tokyoMidnight, Self.tokyo))
        #expect(listed(tokyoMidnight, Self.utc))
        #expect(listed(utcMidnight - 1, Self.utc))
        #expect(!listed(utcMidnight, Self.utc))
    }

    /// Without `now` and `calendar`, the builder reads the clock and calendar dependencies, so
    /// `AppFeature` passes nothing new.
    @Test func theClockAndCalendarDefaultToTheDependencies() {
        let tokyoMidnight: UInt64 = 1_797_692_400
        let late = Self.item(0x01, start: tokyoMidnight - 1_800)
        for (now, expected) in [(tokyoMidnight - 1, true), (tokyoMidnight, false)] {
            let snapshot = withDependencies {
                $0.date.now = Date(timeIntervalSince1970: TimeInterval(now))
                $0.calendar = Self.tokyo
            } operation: {
                Self.build([late], now: nil, calendar: nil)
            }
            #expect((snapshot.going?[late.id.hex] != nil) == expected, "now \(now)")
        }
    }

    // MARK: SocialNotify's event rules agree with EventDetails.isValid

    static let titles = [
        "P", String(repeating: "t", count: 80), "", String(repeating: "t", count: 81), " P", "P ", "P\n",
        "\u{00A0}P", "P\u{2028}", "Pot\nluck", "Pot\u{7}luck", "\u{7F}x", "Pot\u{200D}luck", "Pot\u{200B}luck",
        "e\u{301}", "👨‍👩‍👧", String(repeating: "👍", count: 80), String(repeating: "👍", count: 81),
        String(repeating: "e\u{301}", count: 80), String(repeating: "e\u{301}", count: 81),
    ]
    static let places: [String?] = [
        nil, "x", String(repeating: "p", count: 120), String(repeating: "p", count: 121), "", " ", " x", "x\t",
        "a\u{85}b", "a\u{1}b", "Elm St garden",
    ]
    static let ends: [UInt64?] = [nil, start, start + 1, start - 1, 0]

    @Test func notifyEventAgreesWithEventDetailsOnEverySample() throws {
        var checked = 0, valid = 0
        func check(_ title: String, _ start: UInt64, _ end: UInt64?, _ place: String?) throws {
            let details = EventDetails(title: title, start: start, end: end, place: place)
            let kernel = details.isValid
            #expect(NotifyEvent.isValid(title: title, start: start, end: end, place: place) == kernel,
                    "\(title.debugDescription) \(start) \(String(describing: end)) \(String(describing: place?.debugDescription))")
            // And through the JSON the record carries.
            let json = try JSONDecoder().decode(PacketJSONValue.self, from: JSONEncoder().encode(details))
            #expect((NotifyEvent(json) != nil) == kernel, "json \(title.debugDescription)")
            checked += 1
            if kernel { valid += 1 }
        }
        for title in Self.titles { try check(title, Self.start, nil, nil) }
        for place in Self.places { try check("Potluck", Self.start, nil, place) }
        for end in Self.ends { try check("Potluck", Self.start, end, "Elm St garden") }
        try check("Potluck", 0, nil, nil)
        try check("Potluck", .max, nil, nil)
        // The time bounds: the end of the year 9999 UTC, and 31 days long.
        let latest: UInt64 = 253_402_300_799, month: UInt64 = 31 * 86_400
        try check("Potluck", latest, nil, nil)
        try check("Potluck", latest + 1, nil, nil)
        try check("Potluck", latest - 1, latest, nil)
        try check("Potluck", latest - 1, latest + 1, nil)
        try check("Potluck", latest, .max, nil)
        try check("Potluck", Self.start, Self.start + month, nil)
        try check("Potluck", Self.start, Self.start + month + 1, nil)
        try check("Potluck", 0, month, nil)
        try check("Potluck", 0, month + 1, nil)
        // Both sides are exercised.
        #expect(valid > 5 && checked - valid > 5)
    }

    /// `event` values for the strict-reading checks: readable and valid, readable and invalid, and
    /// unreadable in every way a signed record can carry (explicit `null`, an unknown key, a wrong
    /// type, a fraction, a negative, not an object).
    static let eventSamples: [String] = [
        #"{"title":"Potluck","start":\#(start)}"#,
        #"{"title":"Potluck","start":\#(start),"end":\#(start + 7_200),"place":"Elm St garden"}"#,
        #"{"title":" Potluck","start":\#(start)}"#,
        #"{"title":"Potluck","start":\#(start),"end":\#(start)}"#,
        #"{"title":"Potluck","start":\#(start),"end":\#(start + 31 * 86_400 + 1)}"#,
        #"{"title":"Potluck","start":253402300800}"#,
        #"{"title":"Potluck","start":\#(start),"place":null}"#,
        #"{"title":"Potluck","start":\#(start),"end":null}"#,
        #"{"title":"Potluck","start":\#(start),"place":null,"end":null}"#,
        #"{"title":"Potluck","start":\#(start),"extra":true}"#,
        #"{"title":"Potluck","start":\#(start),"place":5}"#,
        #"{"title":"Potluck","start":\#(start),"end":"\#(start + 1)"}"#,
        #"{"title":"Potluck","start":"\#(start)"}"#,
        #"{"title":"Potluck","start":\#(start).5}"#,
        #"{"title":"Potluck","start":\#(start).0}"#,
        #"{"title":"Potluck","start":-1}"#,
        #"{"title":7,"start":\#(start)}"#,
        #"{"title":"Potluck"}"#,
        #"{"start":\#(start)}"#,
        #"{}"#, #"[]"#, #""Potluck""#, #"null"#, #"true"#,
    ]

    /// `json` as a SocialKernel `JSONValue`, for a signed body built by hand.
    static func kernelJSON(_ json: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
    }

    /// Whether SocialNotify reads `json` as an event the way SocialKernel does: through a real
    /// signed `post` carrying it, decoded as `PostBody` (`RecordEnvelope.decode` re-checks the
    /// typed body against the signature). The judge is silent exactly for the posts the fold drops.
    @Test(arguments: eventSamples)
    func aPostsEventIsReadAsStrictlyAsTheFoldReadsIt(_ json: String) throws {
        let ada = Signer.ephemeral(), me = Signer.ephemeral()
        let scope = SocialKernel.Scope.publicLog(ada.identity)
        let event = try Self.kernelJSON(json)
        let body = JSONValue.object(["text": .string("Bring a dish"), "blobs": .array([]), "event": event])
        let post = try #require(RecordEnvelope(try ada.sign(body, kind: .post, scope: scope, issuedAt: 1_800_000_000_000)))
        let kernel = post.decode(PostBody.self)?.body
        let packetEvent = try JSONDecoder().decode(PacketJSONValue.self, from: Data(json.utf8))
        #expect(NotifyEvent.isReadable(packetEvent) == (kernel != nil))
        #expect((NotifyEvent(packetEvent) != nil) == (kernel?.event?.isValid == true))

        var people = People()
        people.add([try #require(RecordEnvelope(try ada.sign(ProfileBody(displayName: "Ada"), kind: .profile,
                                                             scope: scope, issuedAt: 1)))])
        let snapshot = NotifySnapshotBuilder.build(
            me: me.identity, friends: [ada.identity], blocked: [], requesters: [], people: people, book: CircleBook(),
            hidden: [], myPosts: [], keys: [:], limits: SpreadLimits())
        let decision = NotifyJudge.decide(.inline(recordJSON: post.bytes), snapshot: snapshot,
                                          timeZone: TimeZone(identifier: "UTC")!, locale: Locale(identifier: "en_GB"))
        switch kernel {
        case nil:
            #expect(decision == .silent)
        case let body? where body.event?.isValid == true:
            #expect(decision.title == "Ada posted an event")
        case _?:
            // Readable but invalid: the fold leaves the event out and keeps the post.
            #expect(decision == .banner(title: "Ada posted", body: "Bring a dish"))
        }
    }

    /// The same for the host's change: the judge banners exactly the edits the fold takes, and an
    /// edit with a key `EventEditBody` does not know is dropped by both.
    @Test(arguments: eventSamples + ["unknown key"])
    func anEditIsReadAsStrictlyAsTheFoldReadsIt(_ sample: String) throws {
        let ada = Signer.ephemeral(), me = Signer.ephemeral()
        let scope = SocialKernel.Scope.publicLog(ada.identity)
        let postID = RecordID(unchecked: Data(repeating: 0x01, count: 32))
        let template = try CanonicalJSON.encode(
            EventEditBody(post: postID, event: EventDetails(title: "Potluck", start: Self.start), cancelled: false))
        guard case var .object(fields) = try JSONDecoder().decode(JSONValue.self, from: template) else {
            Issue.record("not an object")
            return
        }
        if sample == "unknown key" {
            fields["note"] = .string("x")
        } else {
            fields["event"] = try Self.kernelJSON(sample)
        }
        let edit = try #require(RecordEnvelope(try ada.sign(JSONValue.object(fields), kind: .eventEdit, scope: scope,
                                                            issuedAt: 1_800_000_000_000)))
        let kernel = edit.decode(EventEditBody.self)?.body

        var people = People()
        people.add([try #require(RecordEnvelope(try ada.sign(ProfileBody(displayName: "Ada"), kind: .profile,
                                                             scope: scope, issuedAt: 1)))])
        let item = FeedItem(id: postID, author: ada.identity, scope: scope, text: "", sortTime: Self.start,
                            event: FeedEvent(details: EventDetails(title: "Potluck", start: Self.start), myAnswer: .going))
        let snapshot = NotifySnapshotBuilder.build(
            me: me.identity, friends: [ada.identity], blocked: [], requesters: [], people: people, book: CircleBook(),
            hidden: [], myPosts: [], keys: [:], feedItems: [item], limits: SpreadLimits(),
            now: Date(timeIntervalSince1970: TimeInterval(Self.start - 3_600)), calendar: Self.utc)
        let decision = NotifyJudge.decide(.inline(recordJSON: edit.bytes), snapshot: snapshot,
                                          timeZone: TimeZone(identifier: "UTC")!, locale: Locale(identifier: "en_GB"))
        if kernel?.event.isValid == true {
            #expect(decision.title?.hasPrefix("Ada changed") == true)
        } else {
            #expect(decision == .silent)
        }
    }

    // MARK: Real records, judged against the built snapshot

    @Test func realEventRecordsBannerOnlyFromTheHost() throws {
        let me = Signer.ephemeral(), ada = Signer.ephemeral(), bob = Signer.ephemeral()
        let scope = SocialKernel.Scope.publicLog(ada.identity)
        func sign<B: Codable & Equatable & Sendable>(_ signer: Signer, _ body: B, _ kind: RecordKind) throws -> Data {
            try #require(RecordEnvelope(try signer.sign(body, kind: kind, scope: scope, issuedAt: 1_800_000_000_000))).bytes
        }
        var people = People()
        people.add([try #require(RecordEnvelope(try ada.sign(ProfileBody(displayName: "Ada"), kind: .profile,
                                                             scope: scope, issuedAt: 1)))])
        let details = EventDetails(title: "Potluck", start: Self.start, place: "Elm St garden")
        let post = try #require(RecordEnvelope(try ada.sign(PostBody(text: "Bring a dish", event: details), kind: .post,
                                                            scope: scope, issuedAt: 1_800_000_000_000)))
        let item = FeedItem(id: post.id, author: ada.identity, scope: scope, text: "Bring a dish", sortTime: Self.start,
                            event: FeedEvent(details: details, myAnswer: .going))
        let snapshot = NotifySnapshotBuilder.build(
            me: me.identity, friends: [ada.identity], blocked: [], requesters: [], people: people, book: CircleBook(),
            hidden: [], myPosts: [], keys: [:], feedItems: [item], limits: SpreadLimits(),
            now: Date(timeIntervalSince1970: TimeInterval(Self.start - 3_600)), calendar: Self.utc)
        func judge(_ record: Data) -> NotifyDecision {
            NotifyJudge.decide(.inline(recordJSON: record), snapshot: snapshot,
                               timeZone: TimeZone(identifier: "America/New_York")!, locale: Locale(identifier: "en_GB"))
        }
        let day = "Sat 19 Dec at 17:00"
        #expect(judge(post.bytes) == .banner(title: "Ada posted an event", body: "Potluck, \(day)"))
        let changed = EventDetails(title: "Potluck at Six", start: Self.start, place: "Elm St garden")
        #expect(judge(try sign(ada, EventEditBody(post: post.id, event: changed, cancelled: false), .eventEdit))
                == .banner(title: "Ada changed Potluck at Six", body: "\(day), Elm St garden"))
        #expect(judge(try sign(ada, EventEditBody(post: post.id, event: details, cancelled: true), .eventEdit))
                == .banner(title: "Ada cancelled Potluck", body: day))
        #expect(judge(try sign(bob, EventEditBody(post: post.id, event: changed, cancelled: true), .eventEdit)) == .silent)
        #expect(judge(try sign(ada, RSVPBody(post: post.id, answer: .going), .rsvp)) == .silent)
    }

    /// The race: the app takes in Ada's cancellation over the mesh first and rewrites the snapshot
    /// (the event now cancelled), then the push with the same cancellation arrives. It still
    /// banners. Once the event is over, it no longer does.
    @Test func aCancelTakenInBeforeItsPushStillBanners() throws {
        let me = Signer.ephemeral(), ada = Signer.ephemeral()
        let scope = SocialKernel.Scope.publicLog(ada.identity)
        var people = People()
        people.add([try #require(RecordEnvelope(try ada.sign(ProfileBody(displayName: "Ada"), kind: .profile,
                                                             scope: scope, issuedAt: 1)))])
        let details = EventDetails(title: "Potluck", start: Self.start, end: Self.start + 7_200)
        let post = try #require(RecordEnvelope(try ada.sign(PostBody(text: "", event: details), kind: .post,
                                                            scope: scope, issuedAt: 1_800_000_000_000)))
        let cancel = try #require(RecordEnvelope(try ada.sign(
            EventEditBody(post: post.id, event: details, cancelled: true), kind: .eventEdit, scope: scope,
            issuedAt: 1_800_000_000_001)))
        // The feed after the fold took in the cancellation.
        let item = FeedItem(id: post.id, author: ada.identity, scope: scope, text: "", sortTime: Self.start,
                            event: FeedEvent(details: details, cancelled: true, myAnswer: .going))
        func judgeCancel(at now: UInt64) -> NotifyDecision {
            let snapshot = NotifySnapshotBuilder.build(
                me: me.identity, friends: [ada.identity], blocked: [], requesters: [], people: people,
                book: CircleBook(), hidden: [], myPosts: [], keys: [:], feedItems: [item], limits: SpreadLimits(),
                now: Date(timeIntervalSince1970: TimeInterval(now)), calendar: Self.utc)
            return NotifyJudge.decide(.inline(recordJSON: cancel.bytes), snapshot: snapshot,
                                      timeZone: TimeZone(identifier: "America/New_York")!,
                                      locale: Locale(identifier: "en_GB"))
        }
        #expect(judgeCancel(at: Self.start - 3_600) == .banner(title: "Ada cancelled Potluck", body: "Sat 19 Dec at 17:00"))
        #expect(judgeCancel(at: Self.start + 7_199) != .silent)       // under way
        #expect(judgeCancel(at: Self.start + 7_200) == .silent)       // over
    }

    /// A host who is a stranger in a large public group (which lists no members, so names nobody)
    /// is named in the change and cancel banners of an event I am going to. Another stranger whose
    /// profile I hold, whose event I am not going to, still gets no name.
    @Test func aStrangerHostInALargePublicGroupIsNamed() throws {
        let fixture = try OpenCircleFixture(participants: 65)
        let me = fixture.me, sid = fixture.joiners[2], tia = fixture.joiners[3]
        let square = SocialKernel.Scope.circle(fixture.id)
        var people = People()
        for (signer, name) in [(sid, "Sid"), (tia, "Tia")] {
            people.add([try #require(RecordEnvelope(try signer.sign(ProfileBody(displayName: name), kind: .profile,
                                                                    scope: .publicLog(signer.identity), issuedAt: 1)))])
        }
        let details = EventDetails(title: "Potluck", start: Self.start)
        let post = try #require(RecordEnvelope(try sid.sign(PostBody(text: "", event: details), kind: .post,
                                                            scope: square, issuedAt: 1_800_000_000_000)))
        let tiasPost = try #require(RecordEnvelope(try tia.sign(PostBody(text: "", event: details), kind: .post,
                                                                scope: square, issuedAt: 1_800_000_000_000)))
        let items = [
            FeedItem(id: post.id, author: sid.identity, scope: square, text: "", sortTime: Self.start,
                     event: FeedEvent(details: details, myAnswer: .going)),
            FeedItem(id: tiasPost.id, author: tia.identity, scope: square, text: "", sortTime: Self.start,
                     event: FeedEvent(details: details, myAnswer: .cantGo)),
        ]
        let snapshot = NotifySnapshotBuilder.build(
            me: me.identity, friends: [], blocked: [], requesters: [], people: people, book: fixture.book,
            hidden: [], myPosts: [], keys: [:], feedItems: items, limits: SpreadLimits(),
            now: Date(timeIntervalSince1970: TimeInterval(Self.start - 3_600)), calendar: Self.utc)
        #expect(snapshot.circles[fixture.id.hex]?.large == true)
        #expect(snapshot.names == [sid.identity.hex: "Sid"])
        func judge<B: Codable & Equatable & Sendable>(_ body: B) throws -> NotifyDecision {
            let record = try #require(RecordEnvelope(try sid.sign(body, kind: .eventEdit, scope: square,
                                                                  issuedAt: 1_800_000_000_001)))
            return NotifyJudge.decide(.inline(recordJSON: record.bytes), snapshot: snapshot,
                                      timeZone: TimeZone(identifier: "UTC")!, locale: Locale(identifier: "en_GB"))
        }
        let moved = EventDetails(title: "Potluck", start: Self.start + 3_600)
        #expect(try judge(EventEditBody(post: post.id, event: moved, cancelled: false))
                == .banner(title: "Sid changed Potluck", body: "Sat 19 Dec at 23:00"))
        #expect(try judge(EventEditBody(post: post.id, event: details, cancelled: true))
                == .banner(title: "Sid cancelled Potluck", body: "Sat 19 Dec at 22:00"))
    }
}

extension NotifyDecision {
    /// The banner's title; nil when silent.
    fileprivate var title: String? {
        guard case let .banner(title, _) = self else { return nil }
        return title
    }
}

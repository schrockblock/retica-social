import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
import SocialNotify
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
        // Task 7 adds `open` to NotifySnapshot.CircleKind; until then the builder maps it to `group`.
        #expect(NotifySnapshot.CircleKind.allCases.map(\.rawValue)
                == CircleKind.allCases.filter { $0 != .open }.map(\.rawValue))
    }

    @Test(arguments: notifyJudgeCases)
    func realRecordsGiveTheExpectedBanner(_ row: NotifyJudgeCase) throws {
        try judge(row)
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

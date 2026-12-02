import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
@testable import SocialFeatures

private let meSigner = Signer.ephemeral()
private let themSigner = Signer.ephemeral()
private let thirdSigner = Signer.ephemeral()
private var me: IdentityHash { meSigner.identity }
private var them: IdentityHash { themSigner.identity }
private var third: IdentityHash { thirdSigner.identity }

/// The test clock: 1 000 000 ms.
private let now = Date(timeIntervalSince1970: 1_000)
private let nowMillis: UInt64 = 1_000_000

private func envelope<Body: Codable & Equatable & Sendable>(
    _ signer: Signer, _ body: Body, _ kind: RecordKind, _ scope: SocialKernel.Scope, at: UInt64
) throws -> RecordEnvelope {
    try #require(RecordEnvelope(signer.sign(body, kind: kind, scope: scope, issuedAt: at)))
}

private func request(_ from: Signer, to: IdentityHash, at: UInt64) throws -> RecordEnvelope {
    try envelope(from, FriendRequestBody(to: to), .friendRequest, .direct(from.identity, to), at: at)
}

private func acceptRecord(_ from: Signer, to: IdentityHash, at: UInt64) throws -> RecordEnvelope {
    try envelope(from, FriendAcceptBody(to: to), .friendAccept, .direct(from.identity, to), at: at)
}

private func unfriendRecord(_ from: Signer, to: IdentityHash, at: UInt64) throws -> RecordEnvelope {
    try envelope(from, UnfriendBody(to: to), .unfriend, .direct(from.identity, to), at: at)
}

private func friendsRoster(_ owner: Signer, members: [IdentityHash], revision: UInt64, at: UInt64) throws -> RecordEnvelope {
    let circle = FriendsCircle.id(of: owner.identity)
    return try envelope(
        owner,
        RosterBody(circle: circle, kind: .friends, name: "Friends", members: members.sorted(), revision: revision),
        .roster, .circle(circle), at: at)
}

private func profileRecord(_ signer: Signer, name: String, at: UInt64) throws -> RecordEnvelope {
    try envelope(signer, ProfileBody(displayName: name), .profile, .publicLog(signer.identity), at: at)
}

/// Matches `delegate(.publish(e))` with `e.id == id`. A record's id hashes its author key, scope,
/// kind, time and body, so equal ids mean the same record (signatures differ run to run).
private func publishes(_ id: RecordID) -> (FriendsFeature.Action) -> Bool {
    { action in
        guard case let .delegate(.publish(envelope)) = action else { return false }
        return envelope.id == id
    }
}

@MainActor
@Suite struct FriendsFeatureTests {
    func makeStore(_ state: FriendsFeature.State) -> TestStoreOf<FriendsFeature> {
        TestStore(initialState: state) {
            FriendsFeature()
        } withDependencies: {
            $0.signer = meSigner
            $0.date.now = now
        }
    }

    func state(_ records: [RecordEnvelope] = []) -> FriendsFeature.State {
        FriendsFeature.State(me: me, myPublicKey: meSigner.publicKey, records: records)
    }

    // MARK: - Receiving

    @Test func receivingAFriendRequestShowsItUnderIncomingAndPublishesNothing() async throws {
        let theirs = try request(themSigner, to: me, at: 500_000)
        let store = makeStore(state())
        await store.send(.recordsStored([theirs])) {
            $0.friendshipRecords = RecordSet([theirs])
            $0.book = FriendBook.rebuild(me: me, from: [theirs])
        }
        #expect(store.state.visibleIncoming == [them])
        #expect(store.state.book.status(of: them) == .requestedByThem)
        #expect(store.state.sortedFriends.isEmpty)
    }

    @Test func theirAcceptOfMyRequestPublishesARosterAndReportsTheNewFriend() async throws {
        let mine = try request(meSigner, to: them, at: 100_000)
        let theirAccept = try acceptRecord(themSigner, to: me, at: 200_000)
        let store = makeStore(state([mine]))
        let roster = try friendsRoster(meSigner, members: [me, them], revision: 1, at: nowMillis)
        await store.send(.recordsStored([theirAccept])) {
            $0.friendshipRecords = RecordSet([mine, theirAccept])
            $0.book = FriendBook.rebuild(me: me, from: [mine, theirAccept])
            $0.circles.apply(try #require(roster.decode(RosterBody.self)))
        }
        await store.receive(publishes(roster.id))
        await store.receive(\.delegate.friendsChanged, [them])
    }

    @Test func storedRecordsThatMatchMyNewestRosterDoNotRepublishIt() async throws {
        // A launch replays everything: the friendship and the roster that already lists it.
        let records = [
            try request(meSigner, to: them, at: 100_000),
            try acceptRecord(themSigner, to: me, at: 200_000),
            try friendsRoster(meSigner, members: [me, them], revision: 1, at: 300_000),
        ]
        let store = makeStore(state())
        await store.send(.recordsStored(records)) {
            $0.friendshipRecords = RecordSet(Array(records[0...1]))
            $0.book = FriendBook.rebuild(me: me, from: Array(records[0...1]))
            $0.circles.apply(try #require(records[2].decode(RosterBody.self)))
        }
        await store.receive(\.delegate.friendsChanged, [them])
        #expect(store.state.friendsRosterRevision == 1)
    }

    @Test func aRecordAlreadyHeldChangesNothing() async throws {
        let theirs = try request(themSigner, to: me, at: 500_000)
        let store = makeStore(state([theirs]))
        await store.send(.recordsStored([theirs]))
    }

    @Test func aFriendsRosterOfAFriendGivesTheirFriendsList() async throws {
        let records = [
            try request(meSigner, to: them, at: 100_000),
            try acceptRecord(themSigner, to: me, at: 200_000),
            try friendsRoster(meSigner, members: [me, them], revision: 1, at: 300_000),
        ]
        let theirRoster = try friendsRoster(themSigner, members: [them, me, third], revision: 4, at: 400_000)
        let store = makeStore(state(records))
        #expect(store.state.friendsList(of: them) == nil)
        await store.send(.recordsStored([theirRoster])) {
            $0.circles.apply(try #require(theirRoster.decode(RosterBody.self)))
        }
        #expect(Set(try #require(store.state.friendsList(of: them))) == [me, third])
        #expect(store.state.friendsList(of: me) == [them])
    }

    /// A roster that drops me reaches me so I learn of it; it must hide their list, not show the
    /// list I just left.
    @Test func aFriendsRosterThatNoLongerListsMeHidesTheirFriendsList() async throws {
        let listed = try friendsRoster(themSigner, members: [them, me, third], revision: 4, at: 400_000)
        let dropped = try friendsRoster(themSigner, members: [them, third], revision: 5, at: 500_000)
        let store = makeStore(state([listed]))
        #expect(Set(try #require(store.state.friendsList(of: them))) == [me, third])
        await store.send(.recordsStored([dropped])) {
            $0.circles.apply(try #require(dropped.decode(RosterBody.self)))
        }
        #expect(store.state.friendsList(of: them) == nil)
        #expect(store.state.profileState(of: them).friends == nil)
    }

    @Test func profilesGiveNames() async throws {
        let profile = try profileRecord(themSigner, name: "Ada", at: 100)
        let store = makeStore(state())
        await store.send(.recordsStored([profile])) {
            $0.people.add([profile])
        }
        #expect(store.state.people.name(of: them) == "Ada")
    }

    // MARK: - Sending a request

    @Test func sendingARequestToAnIdentityPublishesItAndShowsItAsSent() async throws {
        let expected = try request(meSigner, to: them, at: nowMillis)
        let store = makeStore(state())
        await store.send(.sendRequest(.identity(them))) {
            $0.friendshipRecords = RecordSet([expected])
            $0.book = FriendBook.rebuild(me: me, from: [expected])
        }
        await store.receive(publishes(expected.id))
        #expect(store.state.book.outgoing == [them])
    }

    @Test func sendingARequestFromAScannedContactAlsoHandsOnTheirKey() async throws {
        let contact = try #require(ContactID(publicKey: themSigner.publicKey))
        let expected = try request(meSigner, to: them, at: nowMillis)
        let store = makeStore(state())
        await store.send(.sendRequest(.contact(contact))) {
            $0.friendshipRecords = RecordSet([expected])
            $0.book = FriendBook.rebuild(me: me, from: [expected])
        }
        await store.receive(\.delegate.contactLearned, contact)
        await store.receive(publishes(expected.id))
    }

    @Test func aRequestToMyselfIsRefused() async throws {
        let store = makeStore(state())
        await store.send(.sendRequest(.identity(me))) {
            $0.refusal = FriendsFeature.selfRequestMessage
        }
        await store.send(.refusalDismissed) {
            $0.refusal = nil
        }
    }

    @Test func aRequestToAnExistingFriendIsRefused() async throws {
        let records = [
            try profileRecord(themSigner, name: "Ada", at: 50),
            try request(meSigner, to: them, at: 100_000),
            try acceptRecord(themSigner, to: me, at: 200_000),
        ]
        let store = makeStore(state(records))
        await store.send(.sendRequest(.identity(them))) {
            $0.refusal = "You're already friends with Ada."
        }
    }

    @Test func aSecondPendingRequestToTheSamePersonIsRefused() async throws {
        let store = makeStore(state([try request(meSigner, to: them, at: 100_000)]))
        await store.send(.sendRequest(.identity(them))) {
            $0.refusal = FriendsFeature.alreadyRequestedMessage(Self.shortID(them))
        }
    }

    @Test func requestingSomeoneWhoAlreadyAskedMeAcceptsThem() async throws {
        let theirs = try request(themSigner, to: me, at: 100_000)
        let accept = try acceptRecord(meSigner, to: them, at: nowMillis)
        let roster = try friendsRoster(meSigner, members: [me, them], revision: 1, at: nowMillis)
        let store = makeStore(state([theirs]))
        await store.send(.sendRequest(.identity(them))) {
            $0.friendshipRecords = RecordSet([theirs, accept])
            $0.book = FriendBook.rebuild(me: me, from: [theirs, accept])
            $0.circles.apply(try #require(roster.decode(RosterBody.self)))
        }
        await store.receive(publishes(accept.id))
        await store.receive(publishes(roster.id))
        await store.receive(\.delegate.friendsChanged, [them])
    }

    // MARK: - Accept, ignore, unfriend

    @Test func acceptingPublishesAnAcceptThenARosterOfMeAndThemOneRevisionHigher() async throws {
        let theirs = try request(themSigner, to: me, at: 100_000)
        let oldRoster = try friendsRoster(meSigner, members: [me], revision: 3, at: 50_000)
        let accept = try acceptRecord(meSigner, to: them, at: nowMillis)
        let roster = try friendsRoster(meSigner, members: [me, them], revision: 4, at: nowMillis)
        let store = makeStore(state([theirs, oldRoster]))
        #expect(store.state.friendsRosterRevision == 3)
        await store.send(.accept(them)) {
            $0.friendshipRecords = RecordSet([theirs, accept])
            $0.book = FriendBook.rebuild(me: me, from: [theirs, accept])
            $0.circles.apply(try #require(roster.decode(RosterBody.self)))
        }
        await store.receive(publishes(accept.id))
        await store.receive({ action in
            guard case let .delegate(.publish(published)) = action,
                  let record = published.decode(RosterBody.self)
            else { return false }
            return record.author == me
                && record.scope == .circle(FriendsCircle.id(of: me))
                && record.body.kind == .friends
                && record.body.name == "Friends"
                && Set(record.body.members) == [me, them]
                && record.body.members.count == 2
                && record.body.revision == 4
        })
        await store.receive(\.delegate.friendsChanged, [them])
        #expect(store.state.book.status(of: them) == .friends)
        #expect(store.state.friendsRosterRevision == 4)
        #expect(store.state.visibleIncoming.isEmpty)
    }

    @Test func anAcceptIsStampedAfterTheRequestEvenWhenMyClockIsBehind() async throws {
        let theirs = try request(themSigner, to: me, at: 5_000_000)  // their clock is ahead of mine
        let accept = try acceptRecord(meSigner, to: them, at: 5_000_001)
        let roster = try friendsRoster(meSigner, members: [me, them], revision: 1, at: nowMillis)
        let store = makeStore(state([theirs]))
        await store.send(.accept(them)) {
            $0.friendshipRecords = RecordSet([theirs, accept])
            $0.book = FriendBook.rebuild(me: me, from: [theirs, accept])
            $0.circles.apply(try #require(roster.decode(RosterBody.self)))
        }
        await store.receive(publishes(accept.id))
        await store.receive(publishes(roster.id))
        await store.receive(\.delegate.friendsChanged, [them])
    }

    @Test func acceptingWithNoRequestDoesNothing() async throws {
        let store = makeStore(state())
        await store.send(.accept(them))
    }

    @Test func ignoringHidesTheRequestAndPublishesNothing() async throws {
        let theirs = try request(themSigner, to: me, at: 100_000)
        let store = makeStore(state([theirs]))
        await store.send(.ignore(them)) {
            $0.ignored = [them]
        }
        #expect(store.state.visibleIncoming.isEmpty)
        // Still pending, just silent: accepting from their profile still works.
        #expect(store.state.book.status(of: them) == .requestedByThem)
    }

    @Test func unfriendPublishesUnfriendThenARosterWithoutThem() async throws {
        let records = [
            try request(meSigner, to: them, at: 100_000),
            try acceptRecord(themSigner, to: me, at: 200_000),
            try request(meSigner, to: third, at: 100_000),
            try acceptRecord(thirdSigner, to: me, at: 200_000),
            try friendsRoster(meSigner, members: [me, them, third], revision: 2, at: 300_000),
        ]
        let unfriend = try unfriendRecord(meSigner, to: them, at: nowMillis)
        let roster = try friendsRoster(meSigner, members: [me, third], revision: 3, at: nowMillis)
        let store = makeStore(state(records))
        await store.send(.unfriend(them)) {
            let friendship = Array(records[0...3]) + [unfriend]
            $0.friendshipRecords = RecordSet(friendship)
            $0.book = FriendBook.rebuild(me: me, from: friendship)
            $0.circles.apply(try #require(roster.decode(RosterBody.self)))
        }
        await store.receive(publishes(unfriend.id))
        await store.receive({ action in
            guard case let .delegate(.publish(published)) = action,
                  let record = published.decode(RosterBody.self)
            else { return false }
            return Set(record.body.members) == [me, third] && record.body.revision == 3
        })
        await store.receive(\.delegate.friendsChanged, [third])
        #expect(store.state.book.status(of: them) == FriendBook.Status.none)
    }

    @Test func unfriendingSomeoneWhoIsNotAFriendDoesNothing() async throws {
        let store = makeStore(state([try request(themSigner, to: me, at: 100_000)]))
        await store.send(.unfriend(them))
    }

    // MARK: - My code and Scan

    @Test func myCodeAndScanPresentTheirSheets() async throws {
        let store = makeStore(state())
        #expect(store.state.myContact?.identity == me)
        await store.send(.myCodeTapped) { $0.isShowingMyCode = true }
        await store.send(.binding(.set(\.isShowingMyCode, false))) { $0.isShowingMyCode = false }
        await store.send(.scanTapped) { $0.isShowingScanner = true }
        await store.send(.binding(.set(\.isShowingScanner, false))) { $0.isShowingScanner = false }
    }

    @Test func scanningMyOwnCodeSaysSoAndDoesNothing() async throws {
        let mine = try #require(ContactID(publicKey: meSigner.publicKey))
        #expect(FriendsFeature.scanCheck(mine.uri, me: me) == "That's your own code.")
        let store = makeStore(FriendsFeature.State(me: me, myPublicKey: meSigner.publicKey, isShowingScanner: true))
        await store.send(.codeScanned(mine.uri)) {
            $0.isShowingScanner = false
            $0.refusal = "That's your own code."
        }
    }

    @Test func theScannerPassesThroughParseFailures() throws {
        #expect(FriendsFeature.scanCheck("hello", me: me) == ContactID.ParseError.notAContactCode.message)
        let bare = String(repeating: "ab", count: 16)
        #expect(FriendsFeature.scanCheck(bare, me: me) == ContactID.ParseError.noKey.message)
        let theirs = try #require(ContactID(publicKey: themSigner.publicKey))
        #expect(FriendsFeature.scanCheck(theirs.uri, me: me) == nil)
    }

    @Test func scanningTheirCodeSendsThemARequest() async throws {
        let contact = try #require(ContactID(publicKey: themSigner.publicKey))
        let expected = try request(meSigner, to: them, at: nowMillis)
        let store = makeStore(FriendsFeature.State(me: me, myPublicKey: meSigner.publicKey, isShowingScanner: true))
        await store.send(.codeScanned(contact.uri)) {
            $0.isShowingScanner = false
            $0.friendshipRecords = RecordSet([expected])
            $0.book = FriendBook.rebuild(me: me, from: [expected])
        }
        await store.receive(\.delegate.contactLearned, contact)
        await store.receive(publishes(expected.id))
    }

    @Test func scanningGarbageShowsWhyAndSendsNothing() async throws {
        let store = makeStore(FriendsFeature.State(me: me, isShowingScanner: true))
        await store.send(.codeScanned("not a code")) {
            $0.isShowingScanner = false
            $0.refusal = ContactID.ParseError.notAContactCode.message
        }
    }

    // MARK: - Profiles opened from the tab

    @Test func addFriendOnAnOpenedProfileSendsTheRequestAndTheProfileShowsRequested() async throws {
        let profile = try profileRecord(themSigner, name: "Ada", at: 100)
        let expected = try request(meSigner, to: them, at: nowMillis)
        let store = makeStore(state([profile]))
        await store.send(.openProfile(them)) {
            $0.path.append(ProfileFeature.State(
                person: them, me: me, profile: ProfileBody(displayName: "Ada"), profileIssuedAt: 100,
                status: .none, friends: nil, people: $0.people))
        }
        #expect(store.state.path[id: 0]?.primaryButton == .addFriend)
        await store.send(.path(.element(id: 0, action: .addFriendTapped)))
        await store.receive(\.path[id: 0].delegate.sendRequest, them) {
            $0.friendshipRecords = RecordSet([expected])
            $0.book = FriendBook.rebuild(me: me, from: [expected])
            $0.path[id: 0]?.status = .requestedByMe
        }
        await store.receive(publishes(expected.id))
        #expect(store.state.path[id: 0]?.primaryButton == .requested)
    }

    @Test func tappingAFriendOnAProfileOpensTheirProfile() async throws {
        let store = makeStore(state())
        await store.send(.openProfile(them)) {
            $0.path.append(ProfileFeature.State(person: them, me: me))
        }
        await store.send(.path(.element(id: 0, action: .friendTapped(third))))
        await store.receive(\.path[id: 0].delegate.openProfile, third) {
            $0.path[id: 1] = ProfileFeature.State(person: third, me: me)
        }
    }

    // MARK: - The Friends cap (64 in the roster, me included: 63 friends)

    /// Friendship records making me friends with `count` new people, and my roster listing them.
    static func friendships(_ count: Int) throws -> [RecordEnvelope] {
        var records: [RecordEnvelope] = []
        var members: [IdentityHash] = [me]
        for index in 0..<count {
            let friend = Signer.ephemeral()
            records.append(try request(meSigner, to: friend.identity, at: 100 + UInt64(index)))
            records.append(try acceptRecord(friend, to: me, at: 10_000 + UInt64(index)))
            members.append(friend.identity)
        }
        records.append(try friendsRoster(meSigner, members: members, revision: 1, at: 50_000))
        return records
    }

    @Test(arguments: [(62, true), (63, false)])
    func sendingARequestStopsAtTheCap(friends: Int, allowed: Bool) async throws {
        let store = makeStore(state(try Self.friendships(friends)))
        store.exhaustivity = .off
        #expect(store.state.book.friends.count == friends)
        await store.send(.sendRequest(.identity(them)))
        await store.finish()
        #expect(store.state.book.status(of: them) == (allowed ? .requestedByMe : .none))
        #expect(store.state.refusal == (allowed ? nil : FriendsFeature.friendsLimitMessage))
    }

    @Test(arguments: [(62, true), (63, false)])
    func acceptingStopsAtTheCap(friends: Int, allowed: Bool) async throws {
        let theirs = try request(themSigner, to: me, at: 90_000)
        let store = makeStore(state(try Self.friendships(friends) + [theirs]))
        store.exhaustivity = .off
        await store.send(.accept(them))
        await store.finish()
        #expect(store.state.book.status(of: them) == (allowed ? .friends : .requestedByThem))
        #expect(store.state.refusal == (allowed ? nil : FriendsFeature.friendsLimitMessage))
        // Either way the roster holds exactly 64, me included; they are in it only when allowed.
        #expect(store.state.myFriendsCircle?.members.count == 64)
        #expect(store.state.myFriendsCircle?.members.contains(them) == allowed)
        // Answering their request with Add Friend is accepting, so it is capped too.
        if !allowed {
            await store.send(.sendRequest(.identity(them)))
            #expect(store.state.book.status(of: them) == .requestedByThem)
        }
    }

    /// An accept of a request I sent before reaching the cap: they are my friend, but no roster of
    /// 65 is published (every reader would refuse it), and I am told why.
    @Test func anAcceptArrivingOverTheCapPublishesNoRoster() async throws {
        let mine = try request(meSigner, to: them, at: 90)
        let store = makeStore(state(try Self.friendships(63) + [mine]))
        let revision = store.state.friendsRosterRevision
        store.exhaustivity = .off
        await store.send(.recordsStored([try acceptRecord(themSigner, to: me, at: 95_000)]))
        await store.receive(\.delegate.friendsChanged)
        #expect(store.state.book.friends.count == 64)
        #expect(store.state.friendsRosterRevision == revision)
        #expect(store.state.refusal == FriendsFeature.friendsLimitMessage)
    }

    static func shortID(_ id: IdentityHash) -> String { String(id.hex.prefix(8)) }
}

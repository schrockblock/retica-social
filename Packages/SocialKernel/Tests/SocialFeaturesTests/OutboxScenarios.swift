import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
import SocialStore
@testable import SocialFeatures

/// The durable outbox scenarios (`docs/testing/outbox-scenarios.md`): whole phones (`AppWorld`) on a
/// fabric where a packet to an offline phone waits only in the sender's memory
/// (`offlinePackets = .lostUnlessResent`), asserting what the recipient sees, exactly once.
@MainActor
@Suite(.serialized) struct OutboxScenarios {

    // MARK: - The matrix (one test per column, one case per kind)

    @Test(arguments: OutboxKind.allCases)
    func reachableAtSend(_ kind: OutboxKind) async {
        let scene = await OutboxScene.make(kind)
        await scene.act()
        await scene.world.settle()
        #expect(scene.seen() == 1, "\(kind): seen once")
        #expect(await scene.owedRows() == 0, "\(kind): the proof ended the row")
    }

    @Test(arguments: OutboxKind.allCases)
    func unreachableThenReachable(_ kind: OutboxKind) async {
        let scene = await OutboxScene.make(kind)
        scene.recipient.goOffline()
        await scene.act()
        await scene.world.settle()
        #expect(scene.seen() == 0, "\(kind): nothing while away")

        scene.recipient.comeOnline()
        await scene.world.settleThroughOutbox()
        #expect(scene.seen() == 1, "\(kind): seen once on return")
        #expect(await scene.owedRows() == 0, "\(kind): row ended")
    }

    @Test(arguments: OutboxKind.allCases)
    func unreachableAcrossRelaunch(_ kind: OutboxKind) async {
        let scene = await OutboxScene.make(kind)
        scene.recipient.goOffline()
        await scene.act()
        await scene.world.settle()
        // I quit before a path appeared: what the mesh held in memory is gone.
        await scene.sender.relaunch()
        await scene.world.settle()
        #expect(scene.seen() == 0, "\(kind): nothing while away")
        #expect(await scene.owedRows() == 1, "\(kind): still owed after the relaunch")

        scene.recipient.comeOnline()
        await scene.world.settleThroughOutbox()
        #expect(scene.seen() == 1, "\(kind): seen once on return")
        #expect(await scene.owedRows() == 0, "\(kind): row ended")
    }

    @Test(arguments: OutboxKind.allCases)
    func unreachablePastExpiry(_ kind: OutboxKind) async {
        let scene = await OutboxScene.make(kind)
        scene.recipient.goOffline()
        await scene.act()
        await scene.world.settle()
        let record = await scene.publishedRecord()

        // Fifteen days of relaunches and reconnects while they stay away.
        for _ in 0..<3 {
            scene.world.jumpWallClock(by: 5 * 24 * 3600)
            await scene.sender.relaunch()
            await scene.world.settle()
            scene.sender.goOffline()
            scene.sender.comeOnline()
            await scene.world.settleThroughOutbox()
        }
        #expect(await scene.owedRows() == 0, "\(kind): the row expired")
        #expect(scene.world.fabric.packets(of: record, to: scene.recipient.me) == 0,
                "\(kind): an unreachable recipient cost no packet")

        scene.recipient.comeOnline()
        await scene.world.settleThroughOutbox()
        // Only what the recipient pulls on its own still reaches it (an accepted limit).
        #expect(scene.seen() == (kind.pullBacked ? 1 : 0), "\(kind): after expiry")
        #expect(scene.world.fabric.packets(of: record, to: scene.recipient.me) == 0, "\(kind): nothing resent")
    }

    @Test(arguments: OutboxKind.allCases)
    func lostInFlight(_ kind: OutboxKind) async {
        let scene = await OutboxScene.make(kind)
        scene.world.fabric.dropNextPackets(to: scene.recipient.me)
        await scene.act()
        await scene.world.settle()
        let record = await scene.publishedRecord()
        #expect(scene.world.fabric.packets(of: record, to: scene.recipient.me) == 1, "\(kind): one packet, lost")
        #expect(scene.seen() == 0, "\(kind): lost")
        #expect(await scene.owedRows() == 1, "\(kind): no proof, still owed")

        // Past the retry gap they are next heard from.
        scene.world.jumpWallClock(by: 3 * 60)
        scene.recipient.goOffline()
        scene.recipient.comeOnline()
        await scene.world.settleThroughOutbox()
        #expect(scene.seen() == 1, "\(kind): seen once")
        #expect(await scene.owedRows() == 0, "\(kind): row ended")
    }

    @Test(arguments: OutboxKind.allCases.filter { $0.hasCoMember })
    func gotItFromACoMember(_ kind: OutboxKind) async {
        let scene = await OutboxScene.make(kind)
        guard let coMember = scene.coMember else { return }
        scene.recipient.goOffline()
        await scene.act()
        await scene.world.settle()
        scene.sender.goOffline()

        scene.recipient.comeOnline()
        await scene.world.settleThroughOutbox()
        #expect(scene.seen() == 1, "\(kind): got it from \(coMember.name)")

        scene.sender.comeOnline()
        await scene.world.settleThroughOutbox()
        #expect(scene.seen() == 1, "\(kind): still once")
        #expect(await scene.owedRows() == 0, "\(kind): row ended")
    }

    // MARK: - Guards

    /// A proved friend request is not sent again: not at relaunch, not when Bob is next reachable
    /// past the retry gap, not when I reconnect.
    @Test func aDeliveredRecordIsNotSentAgain() async {
        let scene = await OutboxScene.make(.friendRequest)
        await scene.act()
        await scene.world.settle()
        let record = await scene.publishedRecord()
        let (ada, bob, fabric) = (scene.sender, scene.recipient, scene.world.fabric)
        #expect(fabric.packets(of: record, to: bob.me) == 1)

        await ada.relaunch()
        await scene.world.settle()
        scene.world.jumpWallClock(by: 3 * 60)
        bob.goOffline()
        bob.comeOnline()
        await scene.world.settleThroughOutbox()
        ada.goOffline()
        ada.comeOnline()
        await scene.world.settleThroughOutbox()
        #expect(fabric.packets(of: record, to: bob.me) == 1, "sent once, never again")
        #expect(bob.requests == [ada.me])
    }

    /// Bob pulled my post from Cal while I was away (and my relaunch lost what I held for him):
    /// when we meet, his pull's `have` ends my row before any resend.
    @Test func aRecordPulledFromACoMemberIsNotSentAgain() async {
        let scene = await OutboxScene.make(.shortPost)
        let (ada, bob, world) = (scene.sender, scene.recipient, scene.world)
        bob.goOffline()
        await scene.act()
        await world.settle()
        let record = await scene.publishedRecord()
        await ada.relaunch()
        await world.settle()
        ada.goOffline()

        bob.comeOnline()
        await world.settleThroughOutbox()
        #expect(scene.seen() == 1, "from Cal")
        #expect(await scene.owedRows() == 1, "I have not heard from Bob yet")

        ada.comeOnline()
        await world.settleThroughOutbox()
        #expect(await scene.owedRows() == 0, "Bob's have ended it")
        #expect(world.fabric.packets(of: record, to: bob.me) == 0, "no packet: he had it")
        #expect(scene.seen() == 1)
    }

    /// Bob is reachable but every packet to him is lost: the request costs at most
    /// `Outbox.maxAttempts` packets, however often he is reachable, and the row ends at expiry.
    @Test func aRecipientThatNeverProvesCostsAtMostMaxAttemptsPackets() async {
        let scene = await OutboxScene.make(.friendRequest)
        let (ada, bob, world) = (scene.sender, scene.recipient, scene.world)
        world.fabric.dropNextPackets(to: bob.me, count: 1000)
        await scene.act()
        await world.settle()
        let record = await scene.publishedRecord()

        for _ in 0..<20 {
            world.jumpWallClock(by: 3 * 60)
            bob.goOffline()
            bob.comeOnline()
            await world.settleThroughOutbox()
        }
        #expect(world.fabric.packets(of: record, to: bob.me) == Outbox.maxAttempts)
        #expect(await scene.owedRows() == 1, "still owed: nothing proved it")

        world.jumpWallClock(by: 15 * 24 * 3600)
        await ada.relaunch()
        await world.settle()
        bob.goOffline()
        bob.comeOnline()
        await world.settleThroughOutbox()
        #expect(await scene.owedRows() == 0, "expired")
        #expect(world.fabric.packets(of: record, to: bob.me) == Outbox.maxAttempts, "no more after expiry")
        #expect(bob.requests.isEmpty)
    }
}

// MARK: - Scenes

/// The record kinds and scopes the matrix covers.
enum OutboxKind: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case friendRequest, friendAccept, unfriend, shortPost, longPost, rosterAdd, comment

    var testDescription: String { rawValue }

    /// The recipient pulls it from me on its own when I become reachable (a scope we share).
    var pullBacked: Bool {
        switch self {
        case .friendRequest, .friendAccept, .rosterAdd: false
        case .unfriend, .shortPost, .longPost, .comment: true
        }
    }

    /// A third person also holds it and serves it to the recipient.
    var hasCoMember: Bool {
        switch self {
        case .shortPost, .longPost, .comment: true
        default: false
        }
    }

    var recordKind: RecordKind {
        switch self {
        case .friendRequest: .friendRequest
        case .friendAccept: .friendAccept
        case .unfriend: .unfriend
        case .shortPost, .longPost: .post
        case .rosterAdd: .roster
        case .comment: .comment
        }
    }
}

/// One kind's people, set up and on the air, and what the recipient sees.
@MainActor
final class OutboxScene {
    static let shortText = "Picnic at noon"
    static let longText = String(repeating: "a long post about the picnic ", count: 45)
        .trimmingCharacters(in: .whitespaces)
    static let commentText = "Me!"

    let kind: OutboxKind
    let world: AppWorld
    let sender: AppPhone
    let recipient: AppPhone
    let coMember: AppPhone?
    /// The comment kind's post (Ada's), commented on by the sender.
    private var post: RecordID?
    private var group: CircleID?

    private init(kind: OutboxKind, world: AppWorld, sender: AppPhone, recipient: AppPhone, coMember: AppPhone?,
                 post: RecordID? = nil) {
        self.kind = kind
        self.world = world
        self.sender = sender
        self.recipient = recipient
        self.coMember = coMember
        self.post = post
    }

    /// Everyone online and set up; from here on, packets to an offline phone wait only in its
    /// sender's memory.
    static func make(_ kind: OutboxKind) async -> OutboxScene {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let scene: OutboxScene
        switch kind {
        case .friendRequest:
            scene = OutboxScene(kind: kind, world: world, sender: ada, recipient: bob, coMember: nil)
        case .friendAccept:
            ada.scanCode(of: bob)
            await world.settle()
            scene = OutboxScene(kind: kind, world: world, sender: bob, recipient: ada, coMember: nil)
        case .unfriend, .rosterAdd:
            await world.befriend(ada, bob)
            scene = OutboxScene(kind: kind, world: world, sender: ada, recipient: bob, coMember: nil)
        case .shortPost, .longPost:
            let cal = await world.phone("Cal")
            await world.befriend(ada, bob)
            await world.befriend(ada, cal)
            scene = OutboxScene(kind: kind, world: world, sender: ada, recipient: bob, coMember: cal)
        case .comment:
            let cal = await world.phone("Cal")
            await world.befriend(ada, bob)
            await world.befriend(ada, cal)
            let post = ada.post("Who's in?")
            await world.settle()
            scene = OutboxScene(kind: kind, world: world, sender: bob, recipient: cal, coMember: ada, post: post)
        }
        world.fabric.offlinePackets = .lostUnlessResent
        return scene
    }

    /// The sender does the one thing that publishes the record.
    func act() async {
        switch kind {
        case .friendRequest: sender.scanCode(of: recipient)
        case .friendAccept: sender.acceptRequest(from: recipient)
        case .unfriend: sender.unfriend(recipient)
        case .shortPost: sender.post(Self.shortText)
        case .longPost: sender.post(Self.longText)
        case .rosterAdd: group = sender.createGroup("Hill Street", with: [recipient])
        case .comment: if let post { sender.comment(on: post, Self.commentText) }
        }
    }

    /// How many times the recipient sees it (1 for an unfriend: the sender is gone from Friends).
    func seen() -> Int {
        switch kind {
        case .friendRequest: recipient.requests.filter { $0 == sender.me }.count
        case .friendAccept: recipient.friends.filter { $0 == sender.me }.count
        case .unfriend: recipient.friends.contains(sender.me) ? 0 : 1
        case .shortPost: recipient.feedTexts.filter { $0 == Self.shortText }.count
        case .longPost: recipient.feedTexts.filter { $0 == Self.longText }.count
        case .rosterAdd: recipient.pendingGroupIDs.filter { $0 == group }.count
        case .comment:
            post.flatMap { recipient.feedItem($0) }?.comments.filter { $0.text == Self.commentText }.count ?? 0
        }
    }

    /// The record the act published (the sender's newest of its kind).
    func publishedRecord() async -> RecordID {
        let mine = ((try? await sender.recordStore.all([kind.recordKind])) ?? []).filter { $0.author == sender.me }
        guard let newest = mine.last else {
            Issue.record("\(kind): \(sender.name) published nothing")
            return RecordID(unchecked: Data(count: RecordID.length))
        }
        return newest.id
    }

    /// The sender's outbox rows still owing the published record to the recipient (0 or 1).
    func owedRows() async -> Int {
        let record = await publishedRecord()
        let rows = (try? await world.outbox(of: sender.me).rows()) ?? []
        return rows.filter { $0.recipient == recipient.me && $0.record == record }.count
    }
}

extension AppWorld {
    /// Lets `Outbox.reachableSettleDelay` (and a little more) pass, then settles: a retry the
    /// outbox scheduled when someone became reachable has run.
    func settleThroughOutbox() async {
        await wait(seconds: Int(Outbox.reachableSettleDelay.components.seconds) + 2)
        await settle()
    }
}

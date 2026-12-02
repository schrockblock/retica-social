import Foundation
import Testing
import SocialKernel
@testable import SocialFeatures

/// The audience matrix of `docs/testing/audience-scenarios.md`: one row per non-empty cell,
/// asserting only whether the reader sees the post.
enum AudienceKind: String, CaseIterable, Sendable { case publicLog, friendsCircle, group, direct }
enum ReaderRole: String, CaseIterable, Sendable { case member, nonMember, removedAfter, addedAfter }
enum Delivery: String, CaseIterable, Sendable { case inline, oversized, offline, offlineOversized }

struct AudienceCell: Sendable, CustomTestStringConvertible {
    let scope: AudienceKind
    let reader: ReaderRole
    let delivery: Delivery
    let sees: Bool
    var testDescription: String {
        "\(scope.rawValue) / \(reader.rawValue) / \(delivery.rawValue): \(sees ? "sees" : "does not see")"
    }
}

/// Whether the reader sees the post, per the doc's table. nil: the cell is "none".
func expectedSees(_ scope: AudienceKind, _ reader: ReaderRole, _ delivery: Delivery) -> Bool? {
    switch (scope, reader) {
    case (_, .member): return true
    case (_, .nonMember): return false
    case (.direct, .removedAfter), (.direct, .addedAfter): return nil   // parties fixed by the scope id
    case (.publicLog, .removedAfter): return true
    case (_, .removedAfter): return delivery != .offlineOversized
    case (_, .addedAfter): return true
    }
}

let audienceMatrix: [AudienceCell] = AudienceKind.allCases.flatMap { scope in
    ReaderRole.allCases.flatMap { reader in
        Delivery.allCases.compactMap { delivery in
            expectedSees(scope, reader, delivery).map { AudienceCell(scope: scope, reader: reader, delivery: delivery, sees: $0) }
        }
    }
}

private let shortText = "Bins go out tonight."
/// Far over one packet: travels as a nudge and is pulled.
private let longText = String(repeating: "A long post about the street party. ", count: 20)

@MainActor
@Suite struct AudienceScenarios {
    @Test func matrixHasEveryNonEmptyCell() {
        #expect(audienceMatrix.count == 4 * 4 * 4 - 8)
    }

    @Test(arguments: audienceMatrix)
    func audience(_ cell: AudienceCell) async throws {
        let world = SocialWorld()
        let author = world.phone("A")
        let member = world.phone("M")
        let removed = world.phone("R")
        let nonMember = world.phone("N")
        let added = world.phone("D")
        // A knows N and D through another circle, so "every person A knows" includes them.
        await author.createCircle("Book club", kind: .group, members: [nonMember, added])

        let scope: SocialKernel.Scope
        var circle: CircleID?
        switch cell.scope {
        case .publicLog:
            author.befriend(member)
            author.befriend(removed)
            scope = .publicLog(author.me)
        case .friendsCircle:
            let id = await author.createCircle("Friends", kind: .friends, members: [member, removed])
            circle = id
            scope = .circle(id)
        case .group:
            let id = await author.createCircle("Hill Street", kind: .group, members: [member, removed])
            circle = id
            scope = .circle(id)
        case .direct:
            scope = .direct(author.me, member.me)
        }
        await world.settle()

        let reader: Phone = switch cell.reader {
        case .member: member
        case .nonMember: nonMember
        case .removedAfter: removed
        case .addedAfter: added
        }
        let offline = cell.delivery == .offline || cell.delivery == .offlineOversized
        let oversized = cell.delivery == .oversized || cell.delivery == .offlineOversized
        if offline { reader.goOffline() }

        let post = await author.post(oversized ? longText : shortText, to: scope)
        await world.settle()

        switch (cell.reader, circle) {
        case (.removedAfter, nil): author.unfriend(removed)
        case let (.removedAfter, id?): await author.setRoster(id, members: [member])
        case (.addedAfter, nil): author.befriend(added)
        case let (.addedAfter, id?): await author.setRoster(id, members: [member, removed, added])
        default: break
        }
        await world.settle()

        if offline { reader.comeOnline() }
        await world.settle()

        #expect(await reader.sees(post) == cell.sees)
        // The author always holds their own post.
        #expect(await author.sees(post))
    }

    @Test func removedMemberIsRefusedByAThirdMember() async {
        let world = SocialWorld()
        let author = world.phone("A"), member = world.phone("M"), removed = world.phone("R")
        let group = await author.createCircle("Hill Street", kind: .group, members: [member, removed])
        await world.settle()
        await author.setRoster(group, members: [member])
        await world.settle()

        let post = await author.post(longText, to: .circle(group))
        await world.settle()
        #expect(await member.sees(post))

        removed.pull(.circle(group), from: member)
        await world.settle()
        #expect(await removed.sees(post) == false)
    }

    @Test func authorOfflineAtPullTimeIsCoveredByAnotherMember() async {
        let world = SocialWorld()
        let author = world.phone("A"), member = world.phone("M"), late = world.phone("X")
        let group = await author.createCircle("Hill Street", kind: .group, members: [member, late])
        await world.settle()

        late.goOffline()
        let post = await author.post(longText, to: .circle(group))
        await world.settle()
        #expect(await member.sees(post))

        author.goOffline()
        late.comeOnline()
        await world.settle()
        #expect(await late.sees(post))
    }

    @Test func aNonFriendWhoOpensTheProfileSeesPublicPosts() async {
        let world = SocialWorld()
        let author = world.phone("A"), stranger = world.phone("N")
        let post = await author.post(shortText, to: .publicLog(author.me))
        await world.settle()
        #expect(await stranger.sees(post) == false)

        stranger.pull(.publicLog(author.me), from: author)
        await world.settle()
        #expect(await stranger.sees(post))
    }

    /// Cost guard: a post that fits one packet costs exactly one delivery per other member and no pulls.
    @Test(arguments: [2, 5, 64])
    func costGuardInlinePostToNMembers(_ n: Int) async {
        let world = SocialWorld()
        let author = world.phone("A")
        let others = (1..<n).map { world.phone("P\($0)") }
        let group = await author.createCircle("Street", kind: .group, members: others)
        await world.settle()

        let deliveries = world.totalDeliveries, pulls = world.totalPulls
        let post = await author.post(shortText, to: .circle(group))
        await world.settle()
        #expect(world.totalDeliveries - deliveries == n - 1)
        #expect(world.totalPulls - pulls == 0)
        for other in others { #expect(await other.sees(post)) }
    }

    /// Cost guard: a post that does not fit costs one nudge and one pull per other member.
    @Test(arguments: [2, 5])
    func costGuardOversizedPostToNMembers(_ n: Int) async {
        let world = SocialWorld()
        let author = world.phone("A")
        let others = (1..<n).map { world.phone("P\($0)") }
        let group = await author.createCircle("Street", kind: .group, members: others)
        await world.settle()

        let deliveries = world.totalDeliveries, pulls = world.totalPulls
        let post = await author.post(longText, to: .circle(group))
        await world.settle()
        #expect(world.totalDeliveries - deliveries == n - 1)
        #expect(world.totalPulls - pulls == n - 1)
        for other in others { #expect(await other.sees(post)) }
    }
}

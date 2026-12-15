import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
@testable import SocialFeatures

/// "If something I did can't be saved, I am told, nobody is sent it, and I can try again or let it
/// go": whole phones over one in-memory network (`AppWorld`), with a disk that can be full
/// (`PhoneDisk`). The matrix and its gaps are in `docs/testing/save-failure-scenarios.md`.
@MainActor
@Suite struct SaveFailureScenarios {
    /// What I did while the disk was full, and what the notice calls it.
    enum Deed: CaseIterable {
        case friendsPost, publicPost, groupPost, postOnGroupPage, photoPost, comment, reaction

        var title: String {
            switch self {
            case .friendsPost, .publicPost, .groupPost, .postOnGroupPage, .photoPost: "Your post wasn't saved"
            case .comment: "Your comment wasn't saved"
            case .reaction: "Your reaction wasn't saved"
            }
        }
    }

    /// Ada and Bob: friends, in one group, with a post of Ada's both hold.
    @MainActor private struct Scene {
        let world = AppWorld()
        let ada: AppPhone
        let bob: AppPhone
        let group: CircleID
        let old: RecordID

        @MainActor init() async {
            ada = await world.phone("Ada")
            bob = await world.phone("Bob")
            group = await world.group(owner: ada, members: [bob])
            old = ada.post("Before the trouble")
            await world.settle()
        }

        /// Does it on Ada's phone. The result says whether a phone shows it.
        @MainActor func perform(_ deed: Deed) async -> @MainActor (AppPhone) -> Bool {
            let old = old
            switch deed {
            case .comment:
                ada.comment(on: old, "Still here")
                return { $0.feedItem(old)?.comments.map(\.text) == ["Still here"] }
            case .reaction:
                ada.react(on: old, "🎉")
                return { $0.feedItem(old)?.reactions.isEmpty == false }
            case .friendsPost:
                let post = ada.post("New")
                return { $0.sees(post) }
            case .publicPost:
                let post = ada.post("New", to: .everyone)
                return { $0.sees(post) }
            case .groupPost:
                let post = ada.post("New", to: .group(group))
                return { $0.sees(post) }
            case .postOnGroupPage:
                // Judged on the group page itself, which keeps its own copy of the posts.
                _ = ada.postOnGroupPage(group, "New")
                return { [group] in $0.groupPageTexts(group).contains("New") }
            case .photoPost:
                let post = await ada.post(photos: [Picture(seed: 7)], text: "New")
                return { $0.sees(post) }
            }
        }
    }

    private func notice(_ phone: AppPhone) -> UnsavedNotice? { phone.store.withState { $0.unsavedNotice } }

    @Test(arguments: Deed.allCases)
    func whatCantBeSavedIsToldNotSentAndGoesOutWhenItCanBe(_ deed: Deed) async {
        let scene = await Scene()
        let (world, ada, bob) = (scene.world, scene.ada, scene.bob)
        ada.disk.isFull.setValue(true)
        let deliveries = world.totalDeliveries
        let shows = await scene.perform(deed)
        await world.settle()
        #expect(notice(ada)?.title == deed.title)
        #expect(notice(ada)?.letGo == "Discard")
        #expect(shows(ada), "it stays on screen while I decide")
        #expect(world.totalDeliveries == deliveries)
        #expect(!shows(bob))

        // Still full: told again.
        ada.store.send(.unsavedRetryTapped)
        #expect(notice(ada) == nil)
        await world.settle()
        #expect(notice(ada)?.title == deed.title)
        #expect(world.totalDeliveries == deliveries)

        ada.disk.isFull.setValue(false)
        ada.store.send(.unsavedRetryTapped)
        await world.settle()
        #expect(notice(ada) == nil)
        #expect(shows(bob))
        await ada.relaunch()
        await world.settle()
        #expect(shows(ada))
    }

    @Test(arguments: Deed.allCases)
    func whatILetGoLeavesMyScreensAndNeverGoesOut(_ deed: Deed) async {
        let scene = await Scene()
        let (world, ada, bob) = (scene.world, scene.ada, scene.bob)
        let photos = await ada.blobStore.held()
        ada.disk.isFull.setValue(true)
        let shows = await scene.perform(deed)
        await world.settle()
        #expect(notice(ada) != nil)

        ada.store.send(.unsavedLetGoTapped)
        #expect(notice(ada) == nil)
        #expect(!shows(ada))
        #expect(ada.sees(scene.old))
        ada.disk.isFull.setValue(false)
        await world.settle()
        #expect(notice(ada) == nil)
        #expect(!shows(bob))
        #expect(await ada.blobStore.held() == photos)
        await ada.relaunch()
        await world.settle()
        #expect(!shows(ada))
        #expect(!shows(bob))
    }

    /// Deleting is the other way round: letting go brings the post back, trying again removes it.
    @Test(arguments: [true, false])
    func aDeletionThatCantBeSavedIsTold(retry: Bool) async {
        let scene = await Scene()
        let (world, ada, bob) = (scene.world, scene.ada, scene.bob)
        ada.disk.isFull.setValue(true)
        ada.delete(scene.old)
        await world.settle()
        #expect(notice(ada)?.title == "It wasn't deleted")
        #expect(!ada.sees(scene.old))
        #expect(bob.sees(scene.old))

        ada.disk.isFull.setValue(false)
        ada.store.send(retry ? .unsavedRetryTapped : .unsavedLetGoTapped)
        await world.settle()
        #expect(notice(ada) == nil)
        #expect(ada.sees(scene.old) == !retry)
        #expect(bob.sees(scene.old) == !retry)
    }

    /// The very first Friends post writes my Friends list too: one notice, about the post.
    @Test func aFirstFriendsPostThatCantBeSavedIsOneNoticeAndSurvivesARestartOnceSaved() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        ada.disk.isFull.setValue(true)
        let post = ada.post("Anyone here yet?")
        await world.settle()
        #expect(notice(ada)?.title == "Your post wasn't saved")

        ada.disk.isFull.setValue(false)
        ada.store.send(.unsavedRetryTapped)
        await world.settle()
        #expect(notice(ada) == nil)
        await ada.relaunch()
        await world.settle()
        #expect(await ada.stores(post))
        #expect(ada.sees(post))
    }

    /// A change that is not a post. Who it goes to is decided before it is applied, so the member it
    /// removes must still be told when it is saved on the second try.
    @Test func removingAMemberThatCantBeSavedStillReachesThemWhenTriedAgain() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        let group = await world.group(owner: ada, members: [bob, cal])
        ada.disk.isFull.setValue(true)
        ada.removeFromGroup(group, cal)
        await world.settle()
        #expect(notice(ada)?.title == "Your change wasn't saved")
        #expect(notice(ada)?.letGo == "Not Now")
        #expect(cal.groupIDs == [group])

        ada.disk.isFull.setValue(false)
        ada.store.send(.unsavedRetryTapped)
        await world.settle()
        #expect(notice(ada) == nil)
        #expect(cal.groupIDs.isEmpty)
        #expect(bob.members(of: group) == [ada.me, bob.me])
    }

    /// Refused rather than failed: a post for a circle I do not know. No screen offers one now, so
    /// it is handed in where the composer would.
    @Test func aRefusedPostIsToldAndCanBeLetGo() async throws {
        let scene = await Scene()
        let (world, ada) = (scene.world, scene.ada)
        let unknown = CircleID(unchecked: Data(repeating: 9, count: CircleID.length))
        let signed = try ada.signer.sign(PostBody(text: "Lost", media: []), kind: .post, scope: .circle(unknown),
                                         issuedAt: 1_800_000_500_000)
        let post = try #require(RecordEnvelope(signed))
        ada.store.send(.feed(.composer(.delegate(.publish(post)))))
        await world.settle()
        #expect(notice(ada)?.title == "Your post wasn't saved")
        #expect(notice(ada)?.message.hasPrefix("You may no longer be able to do this there.") == true)

        ada.store.send(.unsavedLetGoTapped)
        await world.settle()
        #expect(notice(ada) == nil)
        #expect(ada.store.withState { $0.feed.records[post.id] == nil })
    }

    /// The stored lists can't be read at launch, so a post for one of them waits for nothing.
    @Test(arguments: [true, false])
    func aPostMadeWhileMyListsCantBeReadIsTold(retry: Bool) async {
        let scene = await Scene()
        let (world, ada, bob) = (scene.world, scene.ada, scene.bob)
        ada.disk.rostersUnreadable.setValue(true)
        await ada.relaunch()
        await world.settle()
        #expect(notice(ada) == nil, "nothing of mine is at stake yet")
        let post = ada.post("Hello again")
        await world.settle()
        #expect(notice(ada)?.title == "Your post wasn't saved")
        #expect(!bob.sees(post))

        ada.disk.rostersUnreadable.setValue(false)
        if !retry { ada.store.send(.unsavedLetGoTapped) } else { ada.store.send(.unsavedRetryTapped) }
        await world.settle()
        #expect(notice(ada) == nil)
        #expect(ada.sees(post) == retry)
        #expect(await ada.stores(post) == retry)
        #expect(bob.sees(post) == retry)
    }

    /// Several at once are one notice, and all of them go when tried again.
    @Test func severalFailuresAreOneNotice() async {
        let scene = await Scene()
        let (world, ada, bob) = (scene.world, scene.ada, scene.bob)
        ada.disk.isFull.setValue(true)
        let first = ada.post("One")
        let second = ada.post("Two", to: .everyone)
        await world.settle()
        #expect(notice(ada)?.title == "Some changes weren't saved")

        ada.disk.isFull.setValue(false)
        ada.store.send(.unsavedRetryTapped)
        await world.settle()
        #expect(notice(ada) == nil)
        #expect(bob.sees(first))
        #expect(bob.sees(second))
    }

    /// The guard on it: a failure is tried once per tap, never by itself, sends nothing meanwhile,
    /// and a post that is saved raises no notice.
    @Test func costGuardAFailedSaveIsNotRetriedByItself() async {
        let scene = await Scene()
        let (world, ada) = (scene.world, scene.ada)
        #expect(notice(ada) == nil)
        ada.disk.isFull.setValue(true)
        let deliveries = world.totalDeliveries
        ada.post("New")
        await world.advance(minutes: 10)
        #expect(ada.disk.refusals.value == 1)
        ada.store.send(.unsavedRetryTapped)
        await world.advance(minutes: 10)
        #expect(ada.disk.refusals.value == 2)
        #expect(world.totalDeliveries == deliveries)
    }
}

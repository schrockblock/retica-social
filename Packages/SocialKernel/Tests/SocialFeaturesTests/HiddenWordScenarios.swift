import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
import SocialNotify
@testable import SocialFeatures

/// "I don't see other people's posts, comments or invitations containing a word I hid, and nothing
/// is lost when I change my mind" (`docs/testing/hidden-word-scenarios.md`). Whole phones
/// (`AppWorld`): Ada hides a word; Bob is her friend and fellow group member.
@MainActor
@Suite(.serialized) struct HiddenWordScenarios {
    enum Place: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case friends, everyone, group
        var testDescription: String { rawValue }
    }

    struct Setup {
        let world: AppWorld
        let ada: AppPhone
        let bob: AppPhone
        let group: CircleID
        func audience(_ place: Place) -> AppPhone.Audience {
            switch place {
            case .friends: .friends
            case .everyone: .everyone
            case .group: .group(group)
            }
        }
    }

    func setUp() async -> Setup {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        await world.befriend(ada, bob)
        let group = await world.group(owner: bob, members: [ada])
        return Setup(world: world, ada: ada, bob: bob, group: group)
    }

    /// The texts on Bob's profile, as Ada sees it.
    func profileTexts(_ s: Setup) -> [String] {
        if s.ada.presentedProfile == nil { s.ada.openProfile(s.bob) }
        return s.ada.presentedProfile?.timeline.map(\.text) ?? []
    }

    // MARK: - Posts

    @Test(arguments: Place.allCases, [true, false])
    func aPostWithAHiddenWordIsNowhereAndComesBackWhenIRemoveTheWord(_ place: Place, heldFirst: Bool) async {
        let s = await setUp()
        if !heldFirst { s.ada.hide("spoiler") }
        let bad = s.bob.post("Big SPOILER: it was the butler", to: s.audience(place))
        await s.world.tick()
        let good = s.bob.post("Nothing to see", to: s.audience(place))
        await s.world.settle()
        if heldFirst {
            #expect(s.ada.sees(bad))
            s.ada.openPost(bad)
            s.ada.hide("spoiler")
            await s.world.settle()
            #expect(s.ada.store.withState { $0.feed.detail == nil }, "its open page closes")
        }
        #expect(!s.ada.sees(bad))
        #expect(s.ada.sees(good))
        #expect(profileTexts(s) == ["Nothing to see"])
        if place == .group { #expect(s.ada.groupPageTexts(s.group) == ["Nothing to see"]) }
        #expect(await s.ada.stores(bad), "hidden, not deleted")

        s.ada.unhide("spoiler")
        await s.world.settle()
        #expect(s.ada.sees(bad))
        #expect(profileTexts(s).count == 2)
        if place == .group { #expect(s.ada.groupPageTexts(s.group).count == 2) }
    }

    @Test func theOpenGroupPageFollowsTheList() async {
        let s = await setUp()
        let bad = s.bob.post("A spoiler", to: .group(s.group))
        await s.world.settle()
        #expect(s.ada.groupPageTexts(s.group) == ["A spoiler"])
        s.ada.store.send(.groups(.detail(.presented(.postTapped(bad)))))
        s.ada.hide("spoiler")
        await s.world.settle()
        #expect(s.ada.store.withState { $0.groups.detail?.items.isEmpty == true })
        #expect(s.ada.store.withState { $0.groups.detail?.post == nil })
        s.ada.unhide("spoiler")
        await s.world.settle()
        #expect(s.ada.store.withState { $0.groups.detail?.items.map(\.text) == ["A spoiler"] })
    }

    // MARK: - Events

    enum EventField: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case title, place
        var testDescription: String { rawValue }
    }

    /// An event with a hidden word in its title or place is nowhere (feed, "Coming up") and has no
    /// banner; a change that brings the word into an event I am going to hides it and is silent
    /// too; removing the word brings both back, and then the change would banner.
    @Test(arguments: Place.allCases, EventField.allCases)
    func anEventWithAHiddenWordInItsTitleOrPlaceIsNowhereAndSilent(_ place: Place, _ field: EventField) async throws {
        let s = await setUp()
        s.ada.hide("spoiler")
        await s.world.settle()
        let start = EventScenarios.start
        let bad = field == .title
            ? s.bob.postEvent("Spoiler night", start: start, place: "Elm St", to: s.audience(place))
            : s.bob.postEvent("Film night", start: start, place: "The Spoiler café", to: s.audience(place))
        await s.world.tick()
        let good = s.bob.postEvent("Quiz night", start: start + 3600, place: "Elm St", to: s.audience(place))
        await s.world.settle()
        #expect(!s.ada.sees(bad))
        #expect(s.ada.sees(good))
        #expect(s.ada.upcoming() == [good])
        #expect(s.ada.notification(for: try #require(try await s.bob.recordStore.record(bad))) == .silent)
        #expect(s.ada.notification(for: try #require(try await s.bob.recordStore.record(good))) != .silent)

        s.ada.answer(good, .going)
        await s.world.settle()
        let changed = field == .title
            ? EventDetails(title: "Quiz night: spoiler edition", start: start + 3600, place: "Elm St")
            : EventDetails(title: "Quiz night", start: start + 3600, place: "Spoiler café")
        s.bob.editEvent(good, to: changed)
        await s.world.settle()
        #expect(!s.ada.sees(good))
        #expect(s.ada.upcoming().isEmpty)
        let change = try #require(await s.bob.newestRecord(.eventEdit, in: s.bob.eventScope(s.audience(place))))
        #expect(s.ada.notification(for: change) == .silent)
        #expect(await s.ada.stores(change.id), "hidden, not refused")

        s.ada.unhide("spoiler")
        await s.world.settle()
        #expect(s.ada.sees(bad))
        #expect(s.ada.event(good)?.details == changed)
        #expect(s.ada.notification(for: change) != .silent)
    }

    // MARK: - Comments, and what is mine

    @Test(arguments: Place.allCases)
    func aCommentWithAHiddenWordLeavesAndMyOwnWordsStay(_ place: Place) async {
        let s = await setUp()
        // A group is the one place both of us may post; elsewhere Bob's post carries the comments.
        let post = s.bob.post("Seen the film?", to: s.audience(place))
        await s.world.settle()
        s.bob.comment(on: post, "The spoiler is the butler")
        await s.world.tick()
        s.bob.comment(on: post, "Great film")
        await s.world.tick()
        s.ada.comment(on: post, "My own spoiler")
        let mine = s.ada.post("My spoiler post", to: s.audience(place))
        await s.world.settle()
        #expect(s.ada.feedItem(post)?.comments.count == 3)
        s.ada.hide("spoiler")
        await s.world.settle()
        #expect(s.ada.feedItem(post)?.comments.map(\.text) == ["Great film", "My own spoiler"])
        #expect(s.ada.sees(mine))
        if place == .group {
            s.ada.openGroup(s.group)
            let onPage = s.ada.store.withState { $0.groups.detail?.items[id: post]?.comments.map(\.text) }
            #expect(onPage == ["Great film", "My own spoiler"])
            #expect(s.ada.groupPageTexts(s.group).contains("My spoiler post"))
        }
        // Only Ada's phone hides it.
        #expect(s.bob.feedItem(post)?.comments.count == 3)
        #expect(s.bob.sees(mine))
        s.ada.unhide("spoiler")
        await s.world.settle()
        #expect(s.ada.feedItem(post)?.comments.count == 3)
    }

    // MARK: - Invitations

    @Test func anInvitationToAGroupNamedWithAHiddenWordIsNotShown() async {
        let s = await setUp()
        s.ada.hide("spoiler")
        await s.world.settle()
        let bad = s.bob.createPublicGroup("Spoiler club")
        let good = s.bob.createPublicGroup("Film club")
        await s.world.settle()
        s.bob.invite([s.ada], to: bad)
        s.bob.invite([s.ada], to: good)
        await s.world.settle()
        #expect(s.ada.invitationLines == ["Bob invited you to Film club"])

        // A code I scan myself is my own doing: it shows.
        s.ada.scanGroupCode(of: s.bob, group: bad)
        await s.world.settle()
        #expect(s.ada.invitationLines.count == 2)
    }

    @Test func beingAddedToAGroupNamedWithAHiddenWordIsNotShownUntilIRemoveTheWord() async {
        let s = await setUp()
        s.ada.hide("spoiler")
        await s.world.settle()
        s.bob.createGroup("Spoiler club", with: [s.ada])
        s.bob.createGroup("Film club", with: [s.ada])
        await s.world.settle()
        #expect(s.ada.pendingLines == ["Bob added you to Film club"])
        s.ada.unhide("spoiler")
        await s.world.settle()
        #expect(s.ada.pendingLines.count == 2)
    }

    @Test func aGroupIAmAlreadyInStays() async {
        let s = await setUp()       // "Hill Street", accepted
        s.ada.hide("street")
        await s.world.settle()
        #expect(s.ada.groupIDs == [s.group])
    }

    // MARK: - Restart

    @Test func theListSurvivesARestart() async {
        let s = await setUp()
        let bad = s.bob.post("A spoiler")
        let good = s.bob.post("Fine")
        s.ada.hide("spoiler")
        await s.world.settle()
        await s.ada.relaunch()
        await s.world.settle()
        #expect(s.ada.store.withState { $0.hiddenWords.words.entries } == ["spoiler"])
        #expect(!s.ada.sees(bad))
        #expect(s.ada.sees(good))
    }

    // MARK: - Banners (the shipped judge, on the snapshot the app wrote)

    @Test func noBannerShowsAHiddenWord() async throws {
        let s = await setUp()
        let mine = s.ada.post("Ada's post", to: .group(s.group))
        await s.world.settle()
        func post(_ text: String) throws -> RecordEnvelope {
            try #require(RecordEnvelope(try s.bob.signer.sign(
                PostBody(text: text), kind: .post, scope: .circle(s.group), issuedAt: 1_800_000_100_000)))
        }
        func comment(_ text: String) throws -> RecordEnvelope {
            try #require(RecordEnvelope(try s.bob.signer.sign(
                CommentBody(post: mine, text: text), kind: .comment, scope: .circle(s.group),
                issuedAt: 1_800_000_100_000)))
        }
        func invite(_ name: String) throws -> RecordEnvelope {
            let nonce = CircleNonce(unchecked: Data(repeating: 7, count: 16))
            let pointer = GroupPointer(circle: .derived(owner: s.bob.me, nonce: nonce), owner: s.bob.me,
                                       nonce: nonce, name: name)
            return try #require(RecordEnvelope(try s.bob.signer.sign(
                pointer, kind: .invite, scope: .direct(s.ada.me, s.bob.me), issuedAt: 1_800_000_100_000)))
        }
        func banner(_ record: RecordEnvelope) throws -> NotifyDecision {
            NotifyJudge.decide(.inline(recordJSON: record.bytes), snapshot: try #require(s.ada.snapshot))
        }
        // Past the 140 characters a banner shows: still hidden.
        let long = String(repeating: "word ", count: 40) + "spoiler"
        let bad = try [post("A spoiler"), post(long), comment("The spoiler"), invite("Spoiler club")]
        let good = try [post("Hello"), comment("Hello"), invite("Film club")]
        for record in bad + good { #expect(try banner(record) != .silent) }
        s.ada.hide("spoiler")
        await s.world.settle()
        for record in bad { #expect(try banner(record) == .silent) }
        for record in good { #expect(try banner(record) != .silent) }
        s.ada.unhide("spoiler")
        await s.world.settle()
        for record in bad { #expect(try banner(record) != .silent) }
    }

    // MARK: - Cost

    /// Guard: the list is mine alone. Changing it sends nothing and asks for nothing.
    @Test func costGuardChangingTheListTellsNoOne() async {
        let s = await setUp()
        s.bob.post("A spoiler")
        await s.world.settle()
        let before = (s.world.fabric.deliveries(to: s.bob.me), s.world.fabric.pulls(by: s.ada.me))
        s.ada.hide("spoiler")
        await s.world.settle()
        s.ada.unhide("spoiler")
        await s.world.settle()
        #expect(s.world.fabric.deliveries(to: s.bob.me) == before.0)
        #expect(s.world.fabric.pulls(by: s.ada.me) == before.1)
    }

    // MARK: - The screen's own answers

    @Test func aBlankRepeatedOrOverlongWordIsRefusedWithAReason() async {
        let store = TestStore(initialState: HiddenWordsFeature.State(words: HiddenWords(["Café"]))) {
            HiddenWordsFeature()
        }
        await store.send(.addTapped) { $0.error = HiddenWordsFeature.emptyMessage }
        await store.send(.binding(.set(\.newWord, "cafe"))) { $0.newWord = "cafe"; $0.error = nil }
        await store.send(.addTapped) { $0.error = HiddenWordsFeature.duplicateMessage }
        let long = String(repeating: "a", count: 101)
        await store.send(.binding(.set(\.newWord, long))) { $0.newWord = long; $0.error = nil }
        await store.send(.addTapped) { $0.error = HiddenWordsFeature.tooLongMessage }
        await store.send(.binding(.set(\.newWord, " tea "))) { $0.newWord = " tea "; $0.error = nil }
        await store.send(.addTapped) { $0.words = HiddenWords(["tea", "Café"]); $0.newWord = "" }
        await store.receive(\.delegate.changed)
    }
}

import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
import SocialStore
@testable import SocialFeatures

/// Events in the features (plan 13, lane "features"): the composer's event draft, answering on the
/// feed, a group page and a post's page, the Public question, the host's edit and cancel, "Coming
/// up", delivery interest and the not-saved notice. `FeedItem.event` is built by hand here: the
/// fold that fills it is tested in SocialKernel.
enum EventTestKit {
    static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    /// `FeedUITestKit.now` in Unix seconds (2025-12-01 00:00 UTC).
    static let nowSeconds: UInt64 = 1_764_547_200

    static func id(_ byte: UInt8) -> RecordID {
        RecordID(unchecked: Data(repeating: byte, count: RecordID.length))
    }

    static func item(
        _ byte: UInt8 = 1, author: IdentityHash, scope: SocialKernel.Scope, title: String = "Potluck",
        start: UInt64 = nowSeconds + 3_600, end: UInt64? = nowSeconds + 7_200, place: String? = "Elm St garden",
        cancelled: Bool = false, going: [IdentityHash] = [], myAnswer: RSVPBody.Answer = .none
    ) -> FeedItem {
        FeedItem(id: id(byte), author: author, scope: scope, text: "Bring a dish", sortTime: 10,
                 event: FeedEvent(details: EventDetails(title: title, start: start, end: end, place: place),
                                  cancelled: cancelled, going: going, myAnswer: myAnswer))
    }

    /// People who know `signer` as `name`, from a real profile record.
    static func people(_ signer: Signer, named name: String) throws -> People {
        People.rebuild(from: [try FeedUITestKit.envelope(ProfileBody(displayName: name), kind: .profile,
                                                        scope: .publicLog(signer.identity), issuedAt: 1, by: signer)])
    }
}

// MARK: - Composer

@MainActor
@Suite struct EventComposerTests {
    let signer = Signer.ephemeral()
    var me: IdentityHash { signer.identity }

    func makeStore(_ state: ComposerFeature.State, now: Date = FeedUITestKit.now) -> TestStoreOf<ComposerFeature> {
        TestStore(initialState: state) {
            ComposerFeature()
        } withDependencies: { [signer] in
            $0.signer = signer
            $0.date.now = now
            $0.calendar = EventTestKit.utc
        }
    }

    func published(_ store: TestStoreOf<ComposerFeature>) async -> RecordEnvelope? {
        var envelope: RecordEnvelope?
        await store.receive({ action in
            guard case let .delegate(.publish(published)) = action else { return false }
            envelope = published
            return true
        })
        return envelope
    }

    @Test func theStartDefaultsToTheNextWholeHour() async {
        // 00:00 sharp: the next whole hour is 01:00.
        let store = makeStore(ComposerFeature.State(me: me))
        await store.send(.eventTapped) {
            $0.event = EventDraft(start: Date(timeIntervalSince1970: TimeInterval(EventTestKit.nowSeconds + 3_600)))
        }
        // 10:20 is followed by 11:00.
        let later = FeedUITestKit.now.addingTimeInterval(10 * 3_600 + 20 * 60)
        let other = makeStore(ComposerFeature.State(me: me), now: later)
        await other.send(.eventTapped) {
            $0.event = EventDraft(start: Date(timeIntervalSince1970: TimeInterval(EventTestKit.nowSeconds + 11 * 3_600)))
        }
        // Tapping again keeps the draft.
        await other.send(.eventTapped)
    }

    @Test func anEventWithNoTextIsPostedWithItsTrimmedDetailsAndTheDraftCleared() async throws {
        var state = ComposerFeature.State(me: me)
        let start = Date(timeIntervalSince1970: TimeInterval(EventTestKit.nowSeconds + 3_600))
        state.event = EventDraft(title: "  Potluck \n", start: start, end: start.addingTimeInterval(3_600.7),
                                 place: "   ")
        #expect(state.canPost)
        let store = makeStore(state)
        store.exhaustivity = .off
        await store.send(.postTapped) {
            $0.event = nil
        }
        let envelope = try #require(await published(store))
        let body = try #require(envelope.decode(PostBody.self)?.body)
        #expect(envelope.kind == .post)
        #expect(body.text == "")
        #expect(body.event == EventDetails(title: "Potluck", start: EventTestKit.nowSeconds + 3_600,
                                           end: EventTestKit.nowSeconds + 7_200, place: nil))
    }

    @Test func anInvalidDraftDisablesPostAndIsNeverSent() async {
        let start = Date(timeIntervalSince1970: TimeInterval(EventTestKit.nowSeconds + 3_600))
        let drafts = [
            EventDraft(title: "   ", start: start),
            EventDraft(title: String(repeating: "t", count: 81), start: start),
            EventDraft(title: "Potluck", start: start, end: start),
            EventDraft(title: "Potluck", start: start, place: String(repeating: "p", count: 121)),
            EventDraft(title: "Pot\u{7}luck", start: start),
        ]
        for draft in drafts {
            var state = ComposerFeature.State(me: me, text: "Come along")
            state.event = draft
            #expect(!state.canPost, "\(draft)")
            let store = makeStore(state)
            await store.send(.postTapped) {
                $0.error = ComposerFeature.invalidEventMessage
            }
        }
    }

    @Test func theLimitsThemselvesArePostable() {
        let start = Date(timeIntervalSince1970: TimeInterval(EventTestKit.nowSeconds + 3_600))
        var state = ComposerFeature.State(me: me)
        state.event = EventDraft(title: String(repeating: "t", count: 80), start: start,
                                 end: start.addingTimeInterval(1), place: String(repeating: "p", count: 120))
        #expect(state.canPost)
    }

    @Test func anEventThatHasAlreadyStartedMayBePosted() async throws {
        var state = ComposerFeature.State(me: me)
        state.event = EventDraft(title: "Under way", start: FeedUITestKit.now.addingTimeInterval(-1_800))
        #expect(state.canPost)
        let store = makeStore(state)
        store.exhaustivity = .off
        await store.send(.postTapped)
        let envelope = try #require(await published(store))
        #expect(envelope.decode(PostBody.self)?.body.event?.start == EventTestKit.nowSeconds - 1_800)
    }

    @Test func noEventCanBeAddedWhileAPostIsOnItsWay() async {
        var state = ComposerFeature.State(me: me)
        state.isPosting = true
        let store = makeStore(state)
        // Exhaustive store: no draft appears (posting would clear it without sending it).
        await store.send(.eventTapped)
    }

    @Test func removingTheEventMakesAnOrdinaryPostAgain() async {
        var state = ComposerFeature.State(me: me)
        state.event = EventDraft(title: "Potluck", start: FeedUITestKit.now)
        let store = makeStore(state)
        await store.send(.removeEventTapped) {
            $0.event = nil
        }
        #expect(!store.state.canPost)
    }

    @Test func aFailedPhotoStoreKeepsTheEventAndPostingClearsIt() async throws {
        var state = ComposerFeature.State(me: me)
        state.event = EventDraft(title: "Potluck", start: FeedUITestKit.now)
        let draft = ComposerFeature.Draft(id: UUID(0), encoded: FeedUITestKit.encoded(1))
        state.photos = [draft]
        state.photoOrder = [UUID(0)]
        let store = makeStore(state)
        store.exhaustivity = .off
        await store.send(.postFailed)
        #expect(store.state.event?.title == "Potluck")
        let envelope = try FeedUITestKit.envelope(PostBody(text: ""), kind: .post, scope: .publicLog(me),
                                                  issuedAt: FeedUITestKit.nowMillis, by: signer)
        await store.send(.posted(envelope))
        #expect(store.state.event == nil)
    }

    @Test func theOnePacketNoteCountsTheEvent() async throws {
        // Find the longest text that travels inline with this event, then one more character.
        let start = Date(timeIntervalSince1970: TimeInterval(EventTestKit.nowSeconds + 3_600))
        let draft = EventDraft(title: "Potluck", start: start, place: "Elm St garden")
        let event = try #require(draft.details)
        func fits(_ n: Int, event: EventDetails?) throws -> Bool {
            FeedUITestKit.travelsInline(try FeedUITestKit.envelope(
                PostBody(text: String(repeating: "a", count: n), event: event), kind: .post,
                scope: FeedUITestKit.friends(me), issuedAt: FeedUITestKit.nowMillis, by: signer))
        }
        #expect(try fits(1, event: event))
        var n = 1
        while try fits(n + 1, event: event) { n += 1 }
        // Without the event that text fits easily; with it, one more character does not.
        #expect(try fits(n + 1, event: nil))
        var state = ComposerFeature.State(me: me)
        state.text = String(repeating: "a", count: n + 1)
        let store = makeStore(state)
        await store.send(.binding(.set(\.text, String(repeating: "a", count: n + 1))))
        #expect(store.state.fitsOnePacket)
        await store.send(.binding(.set(\.event, draft))) {
            $0.event = draft
            $0.fitsOnePacket = false
        }
        await store.send(.binding(.set(\.text, String(repeating: "a", count: n)))) {
            $0.text = String(repeating: "a", count: n)
            $0.fitsOnePacket = true
        }
    }
}

// MARK: - A post's page

@MainActor
@Suite struct EventDetailTests {
    let signer = Signer.ephemeral()
    let host = Signer.ephemeral()
    var me: IdentityHash { signer.identity }

    func makeStore(_ state: PostDetailFeature.State, now: Date = FeedUITestKit.now,
                   clock: any Clock<Duration> = ImmediateClock()) -> TestStoreOf<PostDetailFeature> {
        TestStore(initialState: state) {
            PostDetailFeature()
        } withDependencies: { [signer] in
            $0.signer = signer
            $0.date.now = now
            $0.calendar = EventTestKit.utc
            $0.continuousClock = clock
        }
    }

    func published(_ store: TestStoreOf<PostDetailFeature>) async -> RecordEnvelope? {
        var envelope: RecordEnvelope?
        await store.receive({ action in
            guard case let .delegate(.publish(published)) = action else { return false }
            envelope = published
            return true
        })
        return envelope
    }

    func friendsEvent(myAnswer: RSVPBody.Answer = .none, end: UInt64? = EventTestKit.nowSeconds + 7_200,
                      start: UInt64 = EventTestKit.nowSeconds + 3_600, cancelled: Bool = false) -> FeedItem {
        EventTestKit.item(author: host.identity, scope: FeedUITestKit.friends(host.identity), start: start,
                          end: end, cancelled: cancelled, myAnswer: myAnswer)
    }

    func answer(of envelope: RecordEnvelope?) -> RSVPBody? {
        envelope?.decode(RSVPBody.self)?.body
    }

    @Test func goingIsSentInThePostsScope() async throws {
        let item = friendsEvent()
        let store = makeStore(PostDetailFeature.State(me: me, item: item))
        await store.send(.answerTapped(item.id, .going))
        let envelope = try #require(await published(store))
        #expect(envelope.kind == .rsvp)
        #expect(envelope.scope == item.scope)
        #expect(answer(of: envelope) == RSVPBody(post: item.id, answer: .going))
    }

    @Test func tappingMyAnswerTakesItBackAndTheOtherChangesIt() async throws {
        let going = friendsEvent(myAnswer: .going)
        let store = makeStore(PostDetailFeature.State(me: me, item: going))
        await store.send(.answerTapped(going.id, .going))
        #expect(answer(of: await published(store))?.answer == RSVPBody.Answer.none)
        await store.send(.answerTapped(going.id, .cantGo))
        #expect(answer(of: await published(store))?.answer == .cantGo)

        let cantGo = friendsEvent(myAnswer: .cantGo)
        let other = makeStore(PostDetailFeature.State(me: me, item: cantGo))
        await other.send(.answerTapped(cantGo.id, .cantGo))
        #expect(answer(of: await published(other))?.answer == RSVPBody.Answer.none)
        // Taking back what I never said sends nothing.
        let none = makeStore(PostDetailFeature.State(me: me, item: friendsEvent()))
        await none.send(.answerTapped(cantGo.id, .none))
    }

    @Test func aCancelledEventTakesNoAnswer() async {
        let item = friendsEvent(cancelled: true)
        let store = makeStore(PostDetailFeature.State(me: me, item: item))
        await store.send(.answerTapped(item.id, .going))
    }

    @Test func anEndedEventTakesNoAnswerAndOneEndingInASecondDoes() async throws {
        let end = EventTestKit.nowSeconds + 7_200
        let item = friendsEvent(end: end)
        let atEnd = makeStore(PostDetailFeature.State(me: me, item: item),
                              now: Date(timeIntervalSince1970: TimeInterval(end)))
        await atEnd.send(.answerTapped(item.id, .going))
        let justBefore = makeStore(PostDetailFeature.State(me: me, item: item),
                                   now: Date(timeIntervalSince1970: TimeInterval(end) - 1))
        await justBefore.send(.answerTapped(item.id, .going))
        #expect(answer(of: await published(justBefore))?.answer == .going)
    }

    @Test func withNoEndItIsOverAtTheEndOfTheDayItStarts() async throws {
        // Starts 2025-12-01 20:00 UTC; over at 2025-12-02 00:00 UTC.
        let start = EventTestKit.nowSeconds + 20 * 3_600
        let midnight = EventTestKit.nowSeconds + 24 * 3_600
        let item = friendsEvent(end: nil, start: start)
        let after = makeStore(PostDetailFeature.State(me: me, item: item),
                              now: Date(timeIntervalSince1970: TimeInterval(midnight)))
        await after.send(.answerTapped(item.id, .going))
        let before = makeStore(PostDetailFeature.State(me: me, item: item),
                               now: Date(timeIntervalSince1970: TimeInterval(midnight) - 1))
        await before.send(.answerTapped(item.id, .cantGo))
        #expect(answer(of: await published(before))?.answer == .cantGo)
    }

    @Test func anotherPostOrAnOrdinaryPostTakesNoAnswer() async {
        var ordinary = friendsEvent()
        ordinary.event = nil
        let store = makeStore(PostDetailFeature.State(me: me, item: ordinary))
        await store.send(.answerTapped(ordinary.id, .going))
        let event = makeStore(PostDetailFeature.State(me: me, item: friendsEvent()))
        await event.send(.answerTapped(EventTestKit.id(9), .going))
    }

    @Test func theFirstAnswerOnAPublicEventAsksOnceAndIsRemembered() async throws {
        let item = EventTestKit.item(author: host.identity, scope: .publicLog(host.identity))
        let people = try EventTestKit.people(host, named: "Bob")
        let store = makeStore(PostDetailFeature.State(me: me, item: item, people: people))
        await store.send(.answerTapped(item.id, .cantGo)) {
            $0.publicAnswerAlert = AlertState {
                TextState("Answer in public?")
            } actions: {
                ButtonState(action: .answer(item.id, .cantGo)) { TextState("Can't go") }
                ButtonState(role: .cancel) { TextState("Cancel") }
            } message: {
                TextState("Anyone with Bob's ID can see your answer.")
            }
        }
        await store.send(.publicAnswerAlert(.presented(.answer(item.id, .cantGo)))) {
            $0.publicAnswerAlert = nil
            $0.$publicAnswersAgreed.withLock { $0 = true }
        }
        #expect(answer(of: await published(store)) == RSVPBody(post: item.id, answer: .cantGo))
        // Another Public event, later: no question.
        let next = EventTestKit.item(2, author: host.identity, scope: .publicLog(host.identity))
        let again = makeStore(PostDetailFeature.State(me: me, item: next))
        #expect(again.state.publicAnswersAgreed)
        await again.send(.answerTapped(next.id, .going))
        #expect(answer(of: await published(again))?.answer == .going)
    }

    @Test func theQuestionNamesTheHost() {
        #expect(EventAnswering.publicAnswerMessage(hostName: "Bob") == "Anyone with Bob's ID can see your answer.")
    }

    @Test func noToTheQuestionSendsNothingAndAsksAgainNextTime() async {
        let item = EventTestKit.item(author: host.identity, scope: .publicLog(host.identity))
        let store = makeStore(PostDetailFeature.State(me: me, item: item))
        store.exhaustivity = .off
        await store.send(.answerTapped(item.id, .going))
        #expect(store.state.publicAnswerAlert != nil)
        await store.send(.publicAnswerAlert(.dismiss))
        #expect(store.state.publicAnswerAlert == nil)
        #expect(!store.state.publicAnswersAgreed)
        await store.send(.answerTapped(item.id, .going))
        #expect(store.state.publicAnswerAlert != nil)
    }

    @Test func myOwnPublicEventAndTakingBackAskNothing() async throws {
        let mine = EventTestKit.item(author: me, scope: .publicLog(me))
        let store = makeStore(PostDetailFeature.State(me: me, item: mine))
        await store.send(.answerTapped(mine.id, .going))
        #expect(answer(of: await published(store))?.answer == .going)
        let theirs = EventTestKit.item(author: host.identity, scope: .publicLog(host.identity), myAnswer: .going)
        let other = makeStore(PostDetailFeature.State(me: me, item: theirs))
        await other.send(.answerTapped(theirs.id, .going))
        #expect(answer(of: await published(other))?.answer == RSVPBody.Answer.none)
    }

    @Test func aYesAfterTheEventEndedSendsNothing() async {
        let item = EventTestKit.item(author: host.identity, scope: .publicLog(host.identity),
                                     end: EventTestKit.nowSeconds)
        // The question went up while it was still on; the yes comes after it ended.
        var state = PostDetailFeature.State(me: me, item: item)
        state.publicAnswerAlert = EventAnswering.alert(.going, to: item, hostName: "Bob")
        let store = makeStore(state)
        await store.send(.publicAnswerAlert(.presented(.answer(item.id, .going)))) {
            $0.publicAnswerAlert = nil
            $0.$publicAnswersAgreed.withLock { $0 = true }
        }
    }

    // MARK: Host

    func myEvent(going: [IdentityHash] = [], cancelled: Bool = false,
                 end: UInt64? = EventTestKit.nowSeconds + 7_200) -> FeedItem {
        EventTestKit.item(author: me, scope: FeedUITestKit.friends(me), end: end, cancelled: cancelled, going: going)
    }

    @Test func theHostEditsAfterConfirming() async throws {
        let item = myEvent()
        let store = makeStore(PostDetailFeature.State(me: me, item: item))
        let current = try #require(item.event?.details)
        #expect(store.state.canChangeEvent)
        await store.send(.editEventTapped) {
            $0.eventEdit = EventDraft(current)
        }
        var changed = EventDraft(current)
        changed.place = "  Oak St hall "
        changed.start = changed.start.addingTimeInterval(1_800)
        await store.send(.binding(.set(\.eventEdit, changed))) {
            $0.eventEdit = changed
        }
        let details = EventDetails(title: "Potluck", start: current.start + 1_800, end: current.end,
                                   place: "Oak St hall")
        await store.send(.eventEditSaveTapped) {
            $0.confirmEvent = PostDetailFeature.saveEditAlert(details)
        }
        await store.send(.confirmEvent(.presented(.save(details)))) {
            $0.confirmEvent = nil
            $0.eventEdit = nil
        }
        let envelope = try #require(await published(store))
        #expect(envelope.kind == .eventEdit)
        #expect(envelope.scope == item.scope)
        #expect(envelope.decode(EventEditBody.self)?.body == EventEditBody(post: item.id, event: details, cancelled: false))
    }

    @Test func anInvalidEditIsRefusedAndAnUnchangedOneSendsNothing() async throws {
        let item = myEvent()
        let current = try #require(item.event?.details)
        let store = makeStore(PostDetailFeature.State(me: me, item: item))
        var broken = EventDraft(current)
        broken.title = ""
        await store.send(.editEventTapped) { $0.eventEdit = EventDraft(current) }
        await store.send(.binding(.set(\.eventEdit, broken))) { $0.eventEdit = broken }
        #expect(!store.state.canSaveEventEdit)
        await store.send(.eventEditSaveTapped) { $0.error = ComposerFeature.invalidEventMessage }
        await store.send(.binding(.set(\.eventEdit, EventDraft(current)))) {
            $0.eventEdit = EventDraft(current)
            $0.error = nil
        }
        await store.send(.eventEditSaveTapped) { $0.eventEdit = nil }
    }

    @Test func theHostCancelsAfterConfirming() async throws {
        let item = myEvent()
        let store = makeStore(PostDetailFeature.State(me: me, item: item))
        await store.send(.cancelEventTapped) {
            $0.confirmEvent = PostDetailFeature.cancelEventAlert
        }
        await store.send(.confirmEvent(.presented(.cancel))) {
            $0.confirmEvent = nil
        }
        let envelope = try #require(await published(store))
        #expect(envelope.kind == .eventEdit)
        #expect(envelope.decode(EventEditBody.self)?.body
                == EventEditBody(post: item.id, event: item.event!.details, cancelled: true))
    }

    @Test func onlyTheHostMayEditOrCancelAndNotOnceCancelled() async {
        let theirs = friendsEvent()
        let guest = makeStore(PostDetailFeature.State(me: me, item: theirs))
        #expect(!guest.state.canChangeEvent)
        await guest.send(.editEventTapped)
        await guest.send(.cancelEventTapped)

        // Even a confirmation already showing sends nothing once the event is not mine to change
        // (it was cancelled from another of my phones while the question was up).
        for (item, answer) in [(theirs, PostDetailFeature.Action.ConfirmEvent.cancel),
                               (myEvent(cancelled: true), .cancel),
                               (myEvent(cancelled: true), .save(theirs.event!.details))] {
            var state = PostDetailFeature.State(me: me, item: item)
            state.confirmEvent = PostDetailFeature.cancelEventAlert
            let store = makeStore(state)
            await store.send(.editEventTapped)
            await store.send(.confirmEvent(.presented(answer))) {
                $0.confirmEvent = nil
            }
        }

        let cancelled = myEvent(cancelled: true)
        let host = makeStore(PostDetailFeature.State(me: me, item: cancelled))
        #expect(!host.state.canChangeEvent)
        await host.send(.editEventTapped)
        await host.send(.cancelEventTapped)
    }

    @Test func deletingAnEventSomeoneIsGoingToSuggestsCancelling() async throws {
        let guest = Signer.ephemeral().identity
        let item = myEvent(going: [guest])
        let store = makeStore(PostDetailFeature.State(me: me, item: item))
        await store.send(.deleteTapped(item.id)) {
            $0.confirmDelete = PostDetailFeature.deleteEventDialog(item.id)
        }
        // "Cancel Event" there asks the same "can't be undone" question as the page's own button,
        // once the dialog has gone.
        await store.send(.confirmDelete(.presented(.cancelEvent))) {
            $0.confirmDelete = nil
        }
        await store.receive(\.cancelEventAlertDue) {
            $0.confirmEvent = PostDetailFeature.cancelEventAlert
        }
        await store.send(.confirmEvent(.presented(.cancel))) {
            $0.confirmEvent = nil
        }
        let envelope = try #require(await published(store))
        #expect(envelope.decode(EventEditBody.self)?.body.cancelled == true)
        // Delete stays on offer in the same dialog.
        await store.send(.deleteTapped(item.id)) {
            $0.confirmDelete = PostDetailFeature.deleteEventDialog(item.id)
        }
        await store.send(.confirmDelete(.presented(.delete(item.id)))) {
            $0.confirmDelete = nil
        }
        #expect(try #require(await published(store)).kind == .retract)
    }

    /// The delete dialog's "Cancel Event": the alert waits until the dialog has had time to close
    /// (presenting it at once landed while the dialog was still going away).
    @Test func theCancelQuestionWaitsForTheDeleteDialogToClose() async {
        let guest = Signer.ephemeral().identity
        let item = myEvent(going: [guest])
        let clock = TestClock()
        let store = makeStore(PostDetailFeature.State(me: me, item: item), clock: clock)
        await store.send(.deleteTapped(item.id)) {
            $0.confirmDelete = PostDetailFeature.deleteEventDialog(item.id)
        }
        await store.send(.confirmDelete(.presented(.cancelEvent))) {
            $0.confirmDelete = nil
        }
        // Not yet: the dialog is still closing.
        await clock.advance(by: PostDetailFeature.afterDialogDelay - .milliseconds(1))
        #expect(store.state.confirmEvent == nil)
        await clock.advance(by: .milliseconds(1))
        await store.receive(\.cancelEventAlertDue) {
            $0.confirmEvent = PostDetailFeature.cancelEventAlert
        }
    }

    /// The event was cancelled (another device's change folded in) while the dialog closed: no
    /// question comes up.
    @Test func noCancelQuestionWhenTheEventStoppedBeingCancellableMeanwhile() async {
        let guest = Signer.ephemeral().identity
        let item = myEvent(going: [guest])
        let clock = TestClock()
        let store = makeStore(PostDetailFeature.State(me: me, item: item), clock: clock)
        await store.send(.deleteTapped(item.id)) {
            $0.confirmDelete = PostDetailFeature.deleteEventDialog(item.id)
        }
        await store.send(.confirmDelete(.presented(.cancelEvent))) {
            $0.confirmDelete = nil
        }
        let cancelled = myEvent(going: [guest], cancelled: true)
        await store.send(.binding(.set(\.item, cancelled))) {
            $0.item = cancelled
        }
        await clock.advance(by: PostDetailFeature.afterDialogDelay)
        await store.receive(\.cancelEventAlertDue)
        #expect(store.state.confirmEvent == nil)
    }

    @Test func deletingAnEventNobodyElseIsGoingToAsksAsForAPost() async {
        let plain = ConfirmationDialogState<PostDetailFeature.Action.ConfirmDelete> {
            TextState("Delete this post?")
        } actions: {
            ButtonState(role: .destructive, action: .delete(EventTestKit.id(1))) { TextState("Delete") }
            ButtonState(role: .cancel) { TextState("Cancel") }
        } message: {
            TextState("It will be removed for everyone who can see it.")
        }
        let guest = Signer.ephemeral().identity
        for item in [myEvent(), myEvent(going: [me]), myEvent(going: [guest], cancelled: true),
                     myEvent(going: [guest], end: EventTestKit.nowSeconds)] {
            let store = makeStore(PostDetailFeature.State(me: me, item: item))
            await store.send(.deleteTapped(item.id)) {
                $0.confirmDelete = plain
            }
        }
    }
}

// MARK: - Feed and group lists

@MainActor
@Suite struct EventListTests {
    let signer = Signer.ephemeral()
    let host = Signer.ephemeral()
    var me: IdentityHash { signer.identity }

    func makeFeed(_ items: [FeedItem], records: [RecordEnvelope] = [],
                  now: Date = FeedUITestKit.now) -> TestStoreOf<FeedFeature> {
        var state = FeedFeature.State(me: me, people: (try? EventTestKit.people(host, named: "Bob")) ?? People())
        state.items = IdentifiedArray(uniqueElements: items)
        for record in records { state.records[record.id] = ReceivedRecord(record, receivedAt: 1) }
        let store = TestStore(initialState: state) {
            FeedFeature()
        } withDependencies: { [signer] in
            $0.signer = signer
            $0.date.now = now
            $0.calendar = EventTestKit.utc
        }
        return store
    }

    func published(_ store: TestStoreOf<FeedFeature>) async -> RecordEnvelope? {
        var envelope: RecordEnvelope?
        await store.receive({ action in
            guard case let .delegate(.publish(published)) = action else { return false }
            envelope = published
            return true
        })
        return envelope
    }

    @Test func answeringOnTheFeedSendsAndKeepsTheRecord() async throws {
        let item = EventTestKit.item(author: host.identity, scope: FeedUITestKit.friends(host.identity),
                                     myAnswer: .going)
        let store = makeFeed([item])
        store.exhaustivity = .off
        await store.send(.answerTapped(item.id, .going))
        let envelope = try #require(await published(store))
        #expect(envelope.kind == .rsvp)
        #expect(envelope.scope == item.scope)
        #expect(envelope.decode(RSVPBody.self)?.body == RSVPBody(post: item.id, answer: .none))
        // Kept with the fold's records, so it shows (and can be dropped if never stored).
        #expect(store.state.records[envelope.id] != nil)
    }

    @Test func theFeedRefusesAnEndedOrCancelledEvent() async {
        let ended = EventTestKit.item(author: host.identity, scope: FeedUITestKit.friends(host.identity),
                                      end: EventTestKit.nowSeconds)
        let cancelled = EventTestKit.item(2, author: host.identity, scope: FeedUITestKit.friends(host.identity),
                                          cancelled: true)
        let store = makeFeed([ended, cancelled])
        await store.send(.answerTapped(ended.id, .going))
        await store.send(.answerTapped(cancelled.id, .going))
        await store.send(.answerTapped(EventTestKit.id(9), .going))
    }

    @Test func theFeedAsksOnAPublicEventAndTheYesIsSharedWithThePostPage() async throws {
        // A real post record too, so the post's page stays open when the feed refolds.
        let post = try FeedUITestKit.envelope(PostBody(text: "Bring a dish"), kind: .post,
                                              scope: .publicLog(host.identity), issuedAt: 1, by: host)
        var item = EventTestKit.item(author: host.identity, scope: .publicLog(host.identity))
        item.id = post.id
        let store = makeFeed([item], records: [post])
        store.exhaustivity = .off
        await store.send(.postTapped(item.id))
        #expect(store.state.detail?.publicAnswersAgreed == false)
        await store.send(.answerTapped(item.id, .going))
        #expect(store.state.publicAnswerAlert == EventAnswering.alert(.going, to: item, hostName: "Bob"))
        await store.send(.publicAnswerAlert(.presented(.answer(item.id, .going))))
        #expect(try #require(await published(store)).decode(RSVPBody.self)?.body.answer == .going)
        #expect(store.state.publicAnswersAgreed)
        // The open post's page reads the same yes.
        #expect(store.state.detail?.publicAnswersAgreed == true)
    }

    @Test func answerRecordsAreKeptForTheFold() async throws {
        let store = makeFeed([])
        store.exhaustivity = .off
        let rsvp = try FeedUITestKit.envelope(RSVPBody(post: EventTestKit.id(1), answer: .going), kind: .rsvp,
                                              scope: FeedUITestKit.friends(me), issuedAt: 1, by: host)
        let edit = try FeedUITestKit.envelope(
            EventEditBody(post: EventTestKit.id(1), event: EventDetails(title: "x", start: 1), cancelled: true),
            kind: .eventEdit, scope: FeedUITestKit.friends(me), issuedAt: 1, by: host)
        await store.send(.recordsStored([ReceivedRecord(rsvp, receivedAt: 1), ReceivedRecord(edit, receivedAt: 1)]))
        #expect(store.state.records[rsvp.id] != nil)
        #expect(store.state.records[edit.id] != nil)
    }

    @Test func comingUpListsWhatIsAheadSoonestFirst() async {
        let scope = FeedUITestKit.friends(host.identity)
        let later = EventTestKit.item(1, author: host.identity, scope: scope, title: "Later",
                                      start: EventTestKit.nowSeconds + 9_000, end: EventTestKit.nowSeconds + 10_000)
        let soon = EventTestKit.item(2, author: host.identity, scope: scope, title: "Soon")
        let ended = EventTestKit.item(3, author: host.identity, scope: scope, end: EventTestKit.nowSeconds)
        let cancelled = EventTestKit.item(4, author: host.identity, scope: scope, cancelled: true)
        var ordinary = soon
        ordinary.id = EventTestKit.id(5)
        ordinary.event = nil
        let store = makeFeed([later, soon, ended, cancelled, ordinary])
        #expect(store.state.upcoming(now: FeedUITestKit.now, calendar: EventTestKit.utc).map(\.id) == [soon.id, later.id])
        // Once the soon one ends it leaves the list, with nothing sent.
        let afterSoon = Date(timeIntervalSince1970: TimeInterval(EventTestKit.nowSeconds + 7_200))
        #expect(store.state.upcoming(now: afterSoon, calendar: EventTestKit.utc).map(\.id) == [later.id])
        await store.send(.comingUpTapped) { $0.showsUpcoming = true }
        await store.send(.comingUpDismissed) { $0.showsUpcoming = false }
    }

    // MARK: Group page

    func makeGroup(_ kind: CircleKind = .group,
                   now: Date = FeedUITestKit.now) -> (TestStoreOf<GroupDetailFeature>, FeedItem) {
        let circle = Circle(id: CircleID(unchecked: Data(repeating: 7, count: CircleID.length)), kind: kind,
                            owner: host.identity, name: "Hikers", members: [host.identity, me], revision: 1)
        var state = GroupDetailFeature.State(me: me, circle: circle)
        let item = EventTestKit.item(author: host.identity, scope: .circle(circle.id))
        state.items = [item]
        let store = TestStore(initialState: state) {
            GroupDetailFeature()
        } withDependencies: { [signer] in
            $0.signer = signer
            $0.date.now = now
            $0.calendar = EventTestKit.utc
        }
        return (store, item)
    }

    @Test func answeringOnAGroupPageSendsInTheGroupWithNoQuestion() async throws {
        let (store, item) = makeGroup()
        store.exhaustivity = .off
        await store.send(.answerTapped(item.id, .cantGo))
        var envelope: RecordEnvelope?
        await store.receive({ action in
            guard case let .delegate(.publish(published)) = action else { return false }
            envelope = published
            return true
        })
        #expect(envelope?.scope == item.scope)
        #expect(envelope?.decode(RSVPBody.self)?.body == RSVPBody(post: item.id, answer: .cantGo))
    }

    @Test func aGroupPageRefusesAnEndedEvent() async {
        let (store, item) = makeGroup(now: Date(timeIntervalSince1970: TimeInterval(EventTestKit.nowSeconds + 7_200)))
        await store.send(.answerTapped(item.id, .going))
    }

    static func groupAlert(_ answer: RSVPBody.Answer, _ post: RecordID) -> AlertState<PublicAnswerAlert> {
        AlertState {
            TextState("Answer in public?")
        } actions: {
            ButtonState(action: .answer(post, answer)) { TextState(answer == .cantGo ? "Can't go" : "I'm going") }
            ButtonState(role: .cancel) { TextState("Cancel") }
        } message: {
            TextState("Anyone can see your answer in Hikers.")
        }
    }

    /// Anyone may join a public group and see my answer there, as anyone with the host's ID sees
    /// one on a Public event: the same question, remembered by the same yes.
    @Test func aPublicGroupPageAsksFirstAndRemembersTheYes() async throws {
        let (store, item) = makeGroup(.open)
        await store.send(.answerTapped(item.id, .cantGo)) {
            $0.publicAnswerAlert = Self.groupAlert(.cantGo, item.id)
        }
        store.exhaustivity = .off
        await store.send(.publicAnswerAlert(.presented(.answer(item.id, .cantGo))))
        var envelope: RecordEnvelope?
        await store.receive({ action in
            guard case let .delegate(.publish(published)) = action else { return false }
            envelope = published
            return true
        })
        #expect(envelope?.scope == item.scope)
        #expect(envelope?.decode(RSVPBody.self)?.body == RSVPBody(post: item.id, answer: .cantGo))
        #expect(store.state.publicAnswersAgreed)
        // The yes is shared: a Public event's page no longer asks.
        let next = EventTestKit.item(2, author: host.identity, scope: .publicLog(host.identity))
        #expect(PostDetailFeature.State(me: me, item: next).publicAnswersAgreed)
    }

    @Test func noToThePublicGroupQuestionSendsNothing() async {
        let (store, item) = makeGroup(.open)
        await store.send(.answerTapped(item.id, .going)) {
            $0.publicAnswerAlert = Self.groupAlert(.going, item.id)
        }
        await store.send(.publicAnswerAlert(.dismiss)) {
            $0.publicAnswerAlert = nil
        }
        #expect(!store.state.publicAnswersAgreed)
    }

    /// A post's page opened from a public group, or from the feed, asks as the group page does.
    @Test func aPublicGroupEventsPageAndTheFeedAskToo() async throws {
        let (group, item) = makeGroup(.open)
        group.exhaustivity = .off
        await group.send(.postTapped(item.id))
        let page = try #require(group.state.post)
        #expect(page.openGroups == [group.state.circle.id: "Hikers"])
        let detail = TestStore(initialState: page) { PostDetailFeature() } withDependencies: { [signer] in
            $0.signer = signer
            $0.date.now = FeedUITestKit.now
            $0.calendar = EventTestKit.utc
        }
        await detail.send(.answerTapped(item.id, .going)) {
            $0.publicAnswerAlert = Self.groupAlert(.going, item.id)
        }

        let circle = group.state.circle
        var feed = FeedFeature.State(me: me, groups: [circle])
        feed.items = [item]
        let feedStore = TestStore(initialState: feed) { FeedFeature() } withDependencies: { [signer] in
            $0.signer = signer
            $0.date.now = FeedUITestKit.now
            $0.calendar = EventTestKit.utc
        }
        await feedStore.send(.answerTapped(item.id, .going)) {
            $0.publicAnswerAlert = Self.groupAlert(.going, item.id)
        }
        // A private group's event, on the feed: no question.
        var privateCircle = circle
        privateCircle.kind = .group
        var privateFeed = FeedFeature.State(me: me, groups: [privateCircle])
        privateFeed.items = [item]
        let quiet = TestStore(initialState: privateFeed) { FeedFeature() } withDependencies: { [signer] in
            $0.signer = signer
            $0.date.now = FeedUITestKit.now
            $0.calendar = EventTestKit.utc
        }
        quiet.exhaustivity = .off
        await quiet.send(.answerTapped(item.id, .going))
        #expect(quiet.state.publicAnswerAlert == nil)
        await quiet.receive({ action in
            if case .delegate(.publish) = action { return true }
            return false
        })
    }
}

// MARK: - The notification snapshot

/// The snapshot's events-I-am-going-to list is rebuilt from the feed, so every way an answer or a
/// host's change reaches the root must rewrite it: my own from the feed (its cards and the post
/// page opened from it) and from a group page (its cards and its post page, which `GroupsFeature`
/// hands up as its own `publish`), and anyone's once stored.
@Suite struct EventSnapshotTriggerTests {
    let host = Signer.ephemeral()
    let scope = SocialKernel.Scope.circle(CircleID(unchecked: Data(repeating: 7, count: CircleID.length)))

    @Test func answersAndChangesRewriteTheSnapshot() throws {
        let answer = try FeedUITestKit.envelope(RSVPBody(post: EventTestKit.id(1), answer: .going), kind: .rsvp,
                                                scope: scope, issuedAt: 1, by: host)
        let edit = try FeedUITestKit.envelope(
            EventEditBody(post: EventTestKit.id(1), event: EventDetails(title: "x", start: 1), cancelled: true),
            kind: .eventEdit, scope: scope, issuedAt: 1, by: host)
        for record in [answer, edit] {
            for action: AppFeature.Action in [.feed(.delegate(.publish(record))),
                                              .groups(.delegate(.publish(record))),
                                              .sync(.delegate(.stored([record])))] {
                #expect(AppFeature.mayChangeSnapshot(action), "\(record.kind) \(action)")
            }
        }
    }
}

// MARK: - Delivery interest and the not-saved notice

@Suite struct EventInterestTests {
    let host = Signer.ephemeral()
    let ada = Signer.ephemeral()
    let bea = Signer.ephemeral()
    let cy = Signer.ephemeral()
    let scope = SocialKernel.Scope.circle(CircleID(unchecked: Data(repeating: 7, count: CircleID.length)))

    func record<Body: Codable & Equatable & Sendable>(_ body: Body, _ kind: RecordKind, by signer: Signer,
                                                       at issuedAt: UInt64) throws -> RecordEnvelope {
        try FeedUITestKit.envelope(body, kind: kind, scope: scope, issuedAt: issuedAt, by: signer)
    }

    @Test func anAnswerGoesToTheHost() async throws {
        let store = try RecordStore.inMemory()
        let post = try record(PostBody(text: "", event: EventDetails(title: "Potluck", start: 10)), .post, by: host, at: 1)
        _ = try await store.append(post, 1)
        let answer = try record(RSVPBody(post: post.id, answer: .going), .rsvp, by: ada, at: 2)
        #expect(await Interest.of(answer, friends: [bea.identity], store: store) == [host.identity])
    }

    @Test func aChangeGoesToEveryoneGoingInTheOrderTheyAnswered() async throws {
        let store = try RecordStore.inMemory()
        let post = try record(PostBody(text: "", event: EventDetails(title: "Potluck", start: 10)), .post, by: host, at: 1)
        let otherPost = try record(PostBody(text: "", event: EventDetails(title: "Other", start: 10)), .post, by: host, at: 1)
        let answers = [
            try record(RSVPBody(post: post.id, answer: .going), .rsvp, by: bea, at: 5),
            try record(RSVPBody(post: post.id, answer: .going), .rsvp, by: ada, at: 3),
            // Cy went, then could not: not told.
            try record(RSVPBody(post: post.id, answer: .going), .rsvp, by: cy, at: 2),
            try record(RSVPBody(post: post.id, answer: .cantGo), .rsvp, by: cy, at: 4),
            // The host going is never told of their own change.
            try record(RSVPBody(post: post.id, answer: .going), .rsvp, by: host, at: 2),
            // Going to another event does not count.
            try record(RSVPBody(post: otherPost.id, answer: .going), .rsvp, by: cy, at: 6),
        ]
        for record in [post, otherPost] + answers { _ = try await store.append(record, 1) }
        let change = try record(EventEditBody(post: post.id, event: EventDetails(title: "Potluck", start: 20),
                                              cancelled: false), .eventEdit, by: host, at: 7)
        #expect(await Interest.of(change, friends: [], store: store) == [ada.identity, bea.identity])
        // Taking it back: no longer told.
        _ = try await store.append(try record(RSVPBody(post: post.id, answer: .none), .rsvp, by: ada, at: 8), 1)
        #expect(await Interest.of(change, friends: [], store: store) == [bea.identity])
    }

    /// The fold takes an edit only from the post's author in the post's scope, and an answer only
    /// in the post's scope: anything else goes to nobody first, so a forger cannot pick who hears.
    @Test func aForgedOrMisplacedEditOrAnswerGoesToNobody() async throws {
        let store = try RecordStore.inMemory()
        let elsewhere = SocialKernel.Scope.circle(CircleID(unchecked: Data(repeating: 8, count: CircleID.length)))
        let post = try record(PostBody(text: "", event: EventDetails(title: "Potluck", start: 10)), .post, by: host, at: 1)
        _ = try await store.append(post, 1)
        _ = try await store.append(try record(RSVPBody(post: post.id, answer: .going), .rsvp, by: ada, at: 2), 1)
        // Ada also "going" in another scope, where a misplaced edit would look.
        _ = try await store.append(try FeedUITestKit.envelope(RSVPBody(post: post.id, answer: .going), kind: .rsvp,
                                                              scope: elsewhere, issuedAt: 2, by: ada), 1)
        let details = EventDetails(title: "Potluck", start: 20)
        // The host's own edit in the post's scope: Ada.
        let real = try record(EventEditBody(post: post.id, event: details, cancelled: false), .eventEdit, by: host, at: 3)
        #expect(await Interest.of(real, friends: [], store: store) == [ada.identity])
        // Someone else's edit of the host's post: nobody.
        let forged = try record(EventEditBody(post: post.id, event: details, cancelled: true), .eventEdit, by: cy, at: 3)
        #expect(await Interest.of(forged, friends: [], store: store) == [])
        // The host's edit in another scope: nobody.
        let misplaced = try FeedUITestKit.envelope(EventEditBody(post: post.id, event: details, cancelled: false),
                                                   kind: .eventEdit, scope: elsewhere, issuedAt: 3, by: host)
        #expect(await Interest.of(misplaced, friends: [], store: store) == [])
        // An edit of a post this phone does not hold: nobody.
        let unknown = try record(EventEditBody(post: EventTestKit.id(9), event: details, cancelled: false), .eventEdit,
                                 by: host, at: 3)
        #expect(await Interest.of(unknown, friends: [], store: store) == [])
        // An answer in another scope than the post's: nobody (in the post's scope: the host).
        let stray = try FeedUITestKit.envelope(RSVPBody(post: post.id, answer: .going), kind: .rsvp,
                                               scope: elsewhere, issuedAt: 4, by: bea)
        #expect(await Interest.of(stray, friends: [], store: store) == [])
        let answer = try record(RSVPBody(post: post.id, answer: .going), .rsvp, by: bea, at: 4)
        #expect(await Interest.of(answer, friends: [], store: store) == [host.identity])
    }

    @Test func theNoticeNamesAnAnswerAndAnEventChange() throws {
        let answer = try record(RSVPBody(post: EventTestKit.id(1), answer: .going), .rsvp, by: ada, at: 1)
        let edit = try record(EventEditBody(post: EventTestKit.id(1), event: EventDetails(title: "x", start: 1),
                                            cancelled: true), .eventEdit, by: host, at: 1)
        let answerNotice = try #require(UnsavedNotice(records: [answer], refused: false))
        #expect(answerNotice.title == "Your answer wasn't saved")
        #expect(answerNotice.letGo == "Discard")
        let editNotice = try #require(UnsavedNotice(records: [edit], refused: true))
        #expect(editNotice.title == "Your event change wasn't saved")
        #expect(editNotice.letGo == "Discard")
    }
}

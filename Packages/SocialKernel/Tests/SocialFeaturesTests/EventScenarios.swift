import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
import SocialNotify
@testable import SocialFeatures

/// "I can post an event; people answer 'I'm going' or 'Can't go' and everyone who can see it sees
/// the same answers; if the host changes or cancels it, every phone ends on the same details and the
/// people going are told" (`docs/testing/event-scenarios.md`, spec
/// `docs/superpowers/specs/2026-12-17-events-design.md`). Whole phones (`AppWorld`): Ada hosts;
/// Bob and Cal are her friends and, where there is a group, members of it; in the large public
/// group Dan, Eve and Fay are strangers who joined. Each phone has its own calendar and app storage.
///
/// Banners are what the shipped `NotifyJudge` says for the packet the mesh would send, judged
/// against a snapshot the phone actually wrote (`AppPhone.notification(for:)`).
///
/// Not modelled (a pass says nothing about these): the views (event block, form, names list,
/// "Coming up" row, the `TimelineView` that ends an event on screen), the calendar sheet, the
/// notification extension process, clock skew between phones, a phone's time zone changing while
/// it runs, and the live mesh. Everything else in `AppWorld`'s header applies.
@MainActor
@Suite(.serialized) struct EventScenarios {
    /// Who can see the event (the spec's five audiences).
    enum Audience: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case friends, privateGroup, publicGroup, largePublicGroup, everyone
        var testDescription: String { rawValue }
    }

    /// Where the other phone is while a step happens.
    enum Absence: String, CaseIterable, Sendable, CustomTestStringConvertible {
        /// Every phone on the air.
        case online
        /// The phone on the other side of the step is off the air during it, then comes back.
        case offlineThenBack
        /// After the step, the phones on both sides quit and open the app again.
        case restart
        var testDescription: String { rawValue }
    }

    /// Fri 15 Jan 2027 08:00 UTC is the world's start (`AppWorld.wallClock`). The event: Sat 16 Jan
    /// 20:00 to 23:00 UTC.
    static let start: UInt64 = 1_800_129_600
    static let end: UInt64 = start + 3 * 3600
    static let details = EventDetails(title: "Potluck", start: start, end: end, place: "Elm St garden")
    /// The host's change: an hour later, somewhere else.
    static let moved = EventDetails(title: "Potluck", start: start + 3600, end: end + 3600, place: "Church hall")

    @MainActor struct Setup {
        let world: AppWorld
        let audience: Audience
        let ada, bob, cal: AppPhone
        /// The large public group's strangers.
        let others: [AppPhone]
        let group: CircleID?
        let appAudience: AppPhone.Audience
        /// How the group reads in a banner title: " in Hill Street", " in Allotment" or "".
        let inGroup: String

        /// One reconciliation interval, in minutes (the world's `SpreadLimits.reconcileInterval`).
        let reconcileMinutes: Int

        var everyone: [AppPhone] { [ada, bob, cal] + others }
        var scope: SocialKernel.Scope { ada.eventScope(appAudience) }

        /// Lets everything arrive: settles, and in the large group (unless `reconcile` is false)
        /// lets one reconciliation interval pass, so the strangers have it too.
        func deliver(reconcile: Bool = true) async {
            await world.settle()
            if reconcile, audience == .largePublicGroup { await world.advance(minutes: reconcileMinutes) }
        }
    }

    /// `quickReconcile`: the large group reconciles every minute instead of every 5 (for the
    /// lifecycle, which lets reconciliation run after each of its steps). Not for a test that
    /// checks who has a record BEFORE any reconciliation: a settle can take up to 2 minutes.
    func setUp(_ audience: Audience, quickReconcile: Bool = false) async -> Setup {
        let large = audience == .largePublicGroup
        var limits = shrunkSpreadLimits()
        if quickReconcile { limits.reconcileInterval = .seconds(60) }
        let reconcileMinutes = quickReconcile ? 1 : 5
        let world = audience == .publicGroup || large ? AppWorld(limits: limits) : AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        var others: [AppPhone] = []
        if large { for name in ["Dan", "Eve", "Fay"] { others.append(await world.phone(name)) } }
        var group: CircleID?
        var inGroup = ""
        switch audience {
        case .friends, .everyone:
            await world.befriend(ada, bob)
            await world.befriend(ada, cal)
        case .privateGroup:
            group = await world.group(owner: ada, members: [bob, cal])
            inGroup = " in Hill Street"
        case .publicGroup, .largePublicGroup:
            await world.befriend(ada, bob)
            await world.befriend(ada, cal)
            group = await PublicGroupScenarios.publicGroup(in: world, owner: ada, joiners: [bob, cal] + others)
            if large { await world.advance(minutes: reconcileMinutes + 1) }
            inGroup = " in Allotment"
        }
        let appAudience: AppPhone.Audience = switch audience {
        case .friends: .friends
        case .everyone: .everyone
        case .privateGroup, .publicGroup, .largePublicGroup: .group(group!)
        }
        let s = Setup(world: world, audience: audience, ada: ada, bob: bob, cal: cal, others: others, group: group,
                      appAudience: appAudience, inGroup: inGroup, reconcileMinutes: reconcileMinutes)
        if large {
            #expect(ada.snapshot?.circles[group!.hex]?.large == true, "the group is large on the host's phone")
        }
        return s
    }

    /// Posts the standard event from Ada and lets it reach everyone.
    func postEvent(_ s: Setup, _ details: EventDetails = Self.details) async -> RecordID {
        let post = s.ada.postEvent(details.title, start: details.start, end: details.end, place: details.place ?? "",
                                   text: "Bring a dish", to: s.appAudience)
        await s.deliver()
        return post
    }

    /// Runs `action` by `actor`. With `offlineThenBack`, `away` is off the air during it (and
    /// `whileAway` checks it has not arrived), then comes back. With `restart`, `actor` and `away`
    /// quit and open the app again once it has arrived. Reconciliation (large group) runs once, in
    /// the last delivery, before the step's checks on every phone.
    func step<T>(_ absence: Absence, _ s: Setup, actor: AppPhone, away: [AppPhone],
                 whileAway: () -> Void = {}, _ action: () -> T) async -> T {
        if absence == .offlineThenBack { for phone in away { phone.goOffline() } }
        let result = action()
        await s.deliver(reconcile: absence == .online)
        if absence == .offlineThenBack {
            whileAway()
            for phone in away { phone.comeOnline() }
            await s.deliver()
        }
        if absence == .restart {
            for phone in [actor] + away { await phone.relaunch() }
            await s.deliver()
        }
        return result
    }

    func record(_ id: RecordID, on phone: AppPhone) async throws -> RecordEnvelope {
        try #require(try await phone.recordStore.record(id))
    }

    // MARK: - Each audience, from posted to deleted, online / offline then back / after a restart

    @Test(arguments: Audience.allCases, Absence.allCases)
    func anEventFromPostedToDeletedEndsTheSameOnEveryPhone(_ audience: Audience, _ absence: Absence) async throws {
        let s = await setUp(audience, quickReconcile: true)
        // Public events and public groups (large or not) ask before the first answer.
        let isPublic = [.everyone, .publicGroup, .largePublicGroup].contains(audience)

        // Posted.
        let post = await step(absence, s, actor: s.ada, away: [s.bob], whileAway: {
            #expect(!s.bob.sees(newestEvent(s)), "Bob is off the air: not yet")
        }) {
            s.ada.postEvent("Potluck", start: Self.start, end: Self.end, place: "Elm St garden", text: "Bring a dish",
                            to: s.appAudience)
        }
        for phone in s.everyone {
            #expect(phone.event(post) == FeedEvent(details: Self.details), "\(phone.name) sees the event, no answers")
            #expect(phone.upcoming().contains(post), "\(phone.name): Coming up")
        }
        let posted = try await record(post, on: s.ada)
        #expect(s.bob.notification(for: posted)
                == .banner(title: "Ada posted an event\(s.inGroup)", body: "Potluck, \(s.bob.when(Self.start))"))

        // Bob: I'm going. On a Public event his first answer asks first; nowhere else does.
        let bobAsked = await step(absence, s, actor: s.bob, away: [s.ada], whileAway: {
            #expect(s.ada.event(post)?.going == [], "Ada is off the air: not yet")
        }) { s.bob.answer(post, .going) }
        #expect(bobAsked == isPublic)
        for phone in s.everyone {
            #expect(phone.event(post)?.going == [s.bob.me], "\(phone.name)")
            #expect(phone.event(post)?.cantGo == [], "\(phone.name)")
        }
        #expect(s.bob.event(post)?.myAnswer == .going)
        #expect(s.bob.snapshot?.going?[post.hex] == NotifySnapshot.GoingInfo(host: s.ada.me.bytes, title: "Potluck"))
        let going = try #require(await s.bob.newestRecord(.rsvp, in: s.scope))
        #expect(s.ada.notification(for: going) == .silent, "an answer has no banner")

        // Cal: Can't go. Her phone asks on its own (the yes is per device).
        let calAsked = await step(absence, s, actor: s.cal, away: [s.ada], whileAway: {
            #expect(s.ada.event(post)?.cantGo == [], "Ada is off the air: not yet")
        }) { s.cal.answer(post, .cantGo) }
        #expect(calAsked == isPublic)
        for phone in s.everyone {
            #expect(phone.event(post)?.going == [s.bob.me], "\(phone.name)")
            #expect(phone.event(post)?.cantGo == [s.cal.me], "\(phone.name)")
        }

        // Bob changes his mind: Can't go. Never asked again, even after a restart.
        let askedAgain = await step(absence, s, actor: s.bob, away: [s.ada], whileAway: {
            #expect(s.ada.event(post)?.going == [s.bob.me], "Ada is off the air: not yet")
        }) { s.bob.answer(post, .cantGo) }
        #expect(!askedAgain)
        for phone in s.everyone {
            #expect(phone.event(post)?.going == [], "\(phone.name)")
            #expect(phone.event(post)?.cantGo == [s.cal.me, s.bob.me], "\(phone.name)")
        }

        // Bob takes it back (taps Can't go again).
        await step(absence, s, actor: s.bob, away: [s.ada], whileAway: {
            #expect(s.ada.event(post)?.cantGo == [s.cal.me, s.bob.me], "Ada is off the air: not yet")
        }) { _ = s.bob.answer(post, .cantGo) }
        for phone in s.everyone {
            #expect(phone.event(post)?.going == [], "\(phone.name)")
            #expect(phone.event(post)?.cantGo == [s.cal.me], "\(phone.name)")
        }
        #expect(s.bob.event(post)?.myAnswer == RSVPBody.Answer.none)
        #expect(s.bob.snapshot?.going?[post.hex] == nil)

        // And going again, so he is told of the change.
        await step(absence, s, actor: s.bob, away: [s.ada]) { _ = s.bob.answer(post, .going) }
        for phone in s.everyone { #expect(phone.event(post)?.going == [s.bob.me], "\(phone.name)") }

        // Ada moves it an hour later, to the church hall.
        let beforeChange = s.bob.snapshot
        await step(absence, s, actor: s.ada, away: [s.bob], whileAway: {
            #expect(s.bob.event(post)?.details == Self.details, "Bob is off the air: not yet")
        }) { s.ada.editEvent(post, to: Self.moved) }
        for phone in s.everyone {
            #expect(phone.event(post)?.details == Self.moved, "\(phone.name)")
            #expect(phone.event(post)?.changedSinceMyAnswer == (phone === s.bob), "\(phone.name)")
        }
        let change = try #require(await s.ada.newestRecord(.eventEdit, in: s.scope))
        let changed = NotifyDecision.banner(title: "Ada changed Potluck", body: "\(s.bob.when(Self.moved.start)), Church hall")
        #expect(s.bob.notification(for: change, against: beforeChange) == changed, "a push before the app took it in")
        #expect(s.bob.notification(for: change) == changed, "and after")
        #expect(s.cal.notification(for: change) == .silent, "Cal is not going")

        // Ada cancels it.
        let beforeCancel = s.bob.snapshot
        await step(absence, s, actor: s.ada, away: [s.bob], whileAway: {
            #expect(s.bob.event(post)?.cancelled == false, "Bob is off the air: not yet")
        }) { s.ada.cancelEvent(post) }
        for phone in s.everyone {
            #expect(phone.event(post)?.cancelled == true, "\(phone.name)")
            #expect(phone.event(post)?.details == Self.moved, "\(phone.name)")
            #expect(!phone.upcoming().contains(post), "\(phone.name): no longer Coming up")
        }
        #expect(!s.ada.offersEventChanges(post), "a cancelled event cannot be changed")
        let cancel = try #require(await s.ada.newestRecord(.eventEdit, in: s.scope))
        let cancelled = NotifyDecision.banner(title: "Ada cancelled Potluck", body: s.bob.when(Self.moved.start))
        #expect(s.bob.notification(for: cancel, against: beforeCancel) == cancelled, "a push before the app took it in")
        #expect(s.bob.notification(for: cancel) == cancelled, "and after (a cancelled event stays in going until over)")
        #expect(s.cal.notification(for: cancel) == .silent, "Cal is not going")
        // Answers are refused once it is cancelled: nothing is sent.
        let answersBefore = await s.bob.myRecords(.rsvp, in: s.scope).count
        _ = s.bob.answer(post, .cantGo)
        await s.deliver()
        #expect(await s.bob.myRecords(.rsvp, in: s.scope).count == answersBefore, "nothing sent")
        #expect(s.bob.event(post)?.myAnswer == .going)
        #expect(s.ada.event(post)?.going == [s.bob.me])

        // Ada deletes it.
        await step(absence, s, actor: s.ada, away: [s.bob], whileAway: {
            #expect(s.bob.sees(post), "Bob is off the air: not yet")
        }) { s.ada.delete(post) }
        for phone in s.everyone {
            #expect(!phone.sees(post), "\(phone.name)")
            #expect(!phone.upcoming().contains(post), "\(phone.name)")
        }
        #expect(s.bob.snapshot?.going?[post.hex] == nil)
    }

    /// The id of the newest event Ada posted (for the checks inside a step, before it returns).
    func newestEvent(_ s: Setup) -> RecordID {
        s.ada.store.withState { state in
            state.feed.records.values.map(\.envelope)
                .filter { $0.author == s.ada.me && $0.kind == .post }
                .max { ($0.issuedAt, $0.id) < ($1.issuedAt, $1.id) }?.id
        } ?? RecordID(unchecked: Data(count: RecordID.length))
    }

    /// Deleting an event someone is going to, not cancelled: the dialog suggests cancelling;
    /// "Delete" still removes it everywhere without a word, and it leaves Bob's banner list.
    @Test func deletingAnEventPeopleAreGoingToSuggestsCancellingAndStillDeletes() async throws {
        let s = await setUp(.friends)
        let post = await postEvent(s)
        s.bob.answer(post, .going)
        await s.deliver()
        #expect(s.bob.snapshot?.going?[post.hex] != nil)
        s.ada.openPost(post)
        s.ada.store.send(.feed(.detail(.presented(.deleteTapped(post)))))
        let dialog = s.ada.store.withState { $0.feed.detail?.confirmDelete }
        #expect(dialog.map { String(state: $0.title) } == "Delete this event?")
        s.ada.store.send(.feed(.detail(.presented(.confirmDelete(.presented(.delete(post)))))))
        await s.deliver()
        for phone in s.everyone { #expect(!phone.sees(post), "\(phone.name)") }
        #expect(s.bob.snapshot?.going?[post.hex] == nil)
    }

    // MARK: - Order: a change before its event, two changes out of order

    enum Order: String, CaseIterable, Sendable, CustomTestStringConvertible {
        /// The first change, then the event, then the second change.
        case changeBeforeEvent
        /// The event, then the second change, then the first.
        case changesOutOfOrder
        /// The second change, the first, then the event.
        case allReversed
        var testDescription: String { rawValue }
    }

    @Test(arguments: Audience.allCases, Order.allCases)
    func changesArrivingInAnyOrderEndOnTheSameDetailsEverywhere(_ audience: Audience, _ order: Order) async throws {
        let s = await setUp(audience)
        s.bob.goOffline()
        let post = s.ada.postEvent("Potluck", start: Self.start, end: Self.end, place: "Elm St garden", to: s.appAudience)
        await s.world.wait(seconds: 1)
        s.ada.editEvent(post, to: Self.moved)
        await s.world.wait(seconds: 1)
        let last = EventDetails(title: "Potluck supper", start: Self.start + 7200, end: nil, place: "Elm St garden")
        s.ada.editEvent(post, to: last)
        await s.deliver()
        let event = try await record(post, on: s.ada)
        let edits = await s.ada.myRecords(.eventEdit, in: s.scope)
        try #require(edits.count == 2)
        let arrivals: [RecordEnvelope] = switch order {
        case .changeBeforeEvent: [edits[0], event, edits[1]]
        case .changesOutOfOrder: [event, edits[1], edits[0]]
        case .allReversed: [edits[1], edits[0], event]
        }
        // Bob is off the air: these reach his app in this order and nothing else does.
        for record in arrivals {
            s.bob.receive(record, from: s.ada)
            await s.world.settle()
        }
        for phone in s.everyone {
            #expect(phone.event(post)?.details == last, "\(phone.name)")
        }
        // Back on the air, the queued copies change nothing.
        s.bob.comeOnline()
        await s.deliver()
        for phone in s.everyone {
            #expect(phone.event(post)?.details == last, "\(phone.name)")
        }
    }

    /// A cancellation that arrives before the event and before an earlier change: cancelled for
    /// good, on the details the cancellation carried.
    @Test(arguments: [Audience.friends, .privateGroup, .everyone])
    func aCancellationArrivingFirstStaysCancelled(_ audience: Audience) async throws {
        let s = await setUp(audience)
        s.bob.goOffline()
        let post = s.ada.postEvent("Potluck", start: Self.start, end: Self.end, place: "Elm St garden", to: s.appAudience)
        await s.world.wait(seconds: 1)
        s.ada.editEvent(post, to: Self.moved)
        await s.world.wait(seconds: 1)
        s.ada.cancelEvent(post)
        await s.deliver()
        let event = try await record(post, on: s.ada)
        let edits = await s.ada.myRecords(.eventEdit, in: s.scope)
        try #require(edits.count == 2)
        for record in [edits[1], edits[0], event] {
            s.bob.receive(record, from: s.ada)
            await s.world.settle()
        }
        for phone in s.everyone {
            #expect(phone.event(post)?.cancelled == true, "\(phone.name)")
            #expect(phone.event(post)?.details == Self.moved, "\(phone.name)")
        }
    }

    // MARK: - Both sides of "over"

    /// Ada is in UTC, Bob in Tokyo. With an end, the event is over at its end on both phones. With
    /// none, it is over at the end of the day it starts on each reader's own calendar: Sat 16 Jan
    /// 20:00 UTC is Sun 17 Jan 05:00 in Tokyo, so Ada's day ends at Sun 00:00 UTC and Bob's at Mon
    /// 00:00 Tokyo (Sun 15:00 UTC). One second before, the event is open on that phone: answers are
    /// sent and "Coming up" lists it; at the moment, answers are refused and it leaves the list
    /// without a relaunch.
    @Test(arguments: [true, false])
    func anEventIsOpenUntilItIsOverOnEachPhonesOwnClock(hasEnd: Bool) async throws {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob", timeZone: TimeZone(identifier: "Asia/Tokyo")!)
        await world.befriend(ada, bob)
        let post = ada.postEvent("Potluck", start: Self.start, end: hasEnd ? Self.end : nil, place: "Elm St garden")
        await world.settle()
        let scope = ada.eventScope(.friends)
        let adaOver: UInt64 = hasEnd ? Self.end : 1_800_144_000          // Sun 17 Jan 00:00 UTC
        let bobOver: UInt64 = hasEnd ? Self.end : 1_800_198_000          // Mon 18 Jan 00:00 JST
        var checks = [(ada, adaOver), (bob, bobOver)]
        checks.sort { $0.1 < $1.1 }

        func setClock(_ seconds: UInt64) {
            world.jumpWallClock(by: TimeInterval(seconds) - world.wallClock.value.timeIntervalSince1970)
        }
        for (phone, over) in checks {
            // One second before.
            setClock(over - 1)
            let at = Date(timeIntervalSince1970: TimeInterval(over - 1))
            #expect(phone.upcoming(at: at).contains(post), "\(phone.name): Coming up, a second before")
            let before = await phone.myRecords(.rsvp, in: scope).count
            phone.answer(post, .going)
            #expect(phone.event(post)?.myAnswer == .going, "\(phone.name): answered a second before")
            await world.settle()
            #expect(await phone.myRecords(.rsvp, in: scope).count == before + 1, "\(phone.name): sent")
            #expect(phone.snapshot?.going?[post.hex] != nil, "\(phone.name): listed for its banners")

            // At the moment it is over.
            setClock(over)
            let now = Date(timeIntervalSince1970: TimeInterval(over))
            #expect(!phone.upcoming(at: now).contains(post), "\(phone.name): gone from Coming up")
            phone.answer(post, .cantGo)
            #expect(phone.event(post)?.myAnswer == .going, "\(phone.name): refused once over")
            await world.settle()
            #expect(await phone.myRecords(.rsvp, in: scope).count == before + 1, "\(phone.name): nothing sent")
        }
        // The other side of each phone's own line: with no end, Bob's event was still open when
        // Ada's was over.
        if !hasEnd {
            #expect(bob.upcoming(at: Date(timeIntervalSince1970: TimeInterval(adaOver))).contains(post))
        }
    }

    /// Review focus 4: the clocks go forward in London on Sun 28 Mar 2027 at 01:00 UTC. An event
    /// at 10:00 UTC that day with no end is 11:00 on a London phone, and over at Mon 00:00 London
    /// (BST), which is Sun 23:00 UTC; on a UTC phone it reads 10:00 and is over at Mon 00:00 UTC.
    @Test func anEventOnTheDayTheClocksChangeReadsAndEndsByTheReadersClock() async throws {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob", timeZone: TimeZone(identifier: "Europe/London")!)
        let cal = await world.phone("Cal")
        await world.befriend(ada, bob)
        await world.befriend(ada, cal)
        let start: UInt64 = 1_806_228_000                                // Sun 28 Mar 2027 10:00 UTC
        let post = ada.postEvent("Spring fair", start: start)
        await world.settle()
        let posted = try await record(post, on: ada)
        guard case let .banner(_, bobBody) = bob.notification(for: posted),
              case let .banner(_, calBody) = cal.notification(for: posted)
        else {
            Issue.record("no banner")
            return
        }
        #expect(bobBody.contains("28 Mar") && bobBody.contains("11:00"), "\(bobBody)")
        #expect(calBody.contains("28 Mar") && calBody.contains("10:00"), "\(calBody)")
        let londonMidnight = Date(timeIntervalSince1970: 1_806_274_800)  // Sun 23:00 UTC
        let utcMidnight = Date(timeIntervalSince1970: 1_806_278_400)     // Mon 00:00 UTC
        #expect(bob.upcoming(at: londonMidnight.addingTimeInterval(-1)).contains(post))
        #expect(!bob.upcoming(at: londonMidnight).contains(post))
        #expect(cal.upcoming(at: londonMidnight).contains(post))
        #expect(cal.upcoming(at: utcMidnight.addingTimeInterval(-1)).contains(post))
        #expect(!cal.upcoming(at: utcMidnight).contains(post))
    }

    // MARK: - A change made before my answer that reaches me after it

    /// Bob is off the air when Ada moves the event; he taps "I'm going" on the old details, then
    /// comes back. The change reached his phone after his answer: flagged. The other side: the
    /// change reached him first, then he answered: not flagged.
    @Test(arguments: [true, false])
    func aChangeIsFlaggedWhenItReachesMeAfterMyAnswer(reachesMeAfter: Bool) async throws {
        let s = await setUp(.friends)
        let post = await postEvent(s)
        if reachesMeAfter { s.bob.goOffline() }
        s.ada.editEvent(post, to: Self.moved)
        await s.deliver()
        s.bob.answer(post, .going)
        await s.deliver()
        if reachesMeAfter {
            #expect(s.bob.event(post)?.details == Self.details, "Bob is off the air: not yet")
            s.bob.comeOnline()
            await s.deliver()
        }
        #expect(s.bob.event(post)?.details == Self.moved)
        #expect(s.ada.event(post)?.going == [s.bob.me])
        #expect(s.bob.event(post)?.changedSinceMyAnswer == reachesMeAfter)
    }

    // MARK: - Answering from each place

    /// A card in the feed, a card on the group page and the post's own page all answer the same
    /// way, and the group page never asks the Public question.
    @Test func answersFromTheFeedTheGroupPageAndThePostPageAreTheSame() async throws {
        let s = await setUp(.privateGroup)
        let group = try #require(s.group)
        let post = await postEvent(s)
        s.bob.answerOnGroupPage(group, post, .going)
        s.cal.answerOnPostPage(post, .cantGo)
        await s.deliver()
        for phone in s.everyone {
            #expect(phone.event(post)?.going == [s.bob.me], "\(phone.name)")
            #expect(phone.event(post)?.cantGo == [s.cal.me], "\(phone.name)")
        }
        #expect(s.bob.store.withState { $0.groups.detail?.items[id: post]?.event?.myAnswer } == .going)
        s.bob.answerOnGroupPage(group, post, .going)      // the same again: taken back
        await s.deliver()
        for phone in s.everyone { #expect(phone.event(post)?.going == [], "\(phone.name)") }
    }

    /// The Public question, answered No: nothing is sent, and it is asked again next time.
    @Test func sayingNoToThePublicQuestionSendsNothing() async throws {
        let s = await setUp(.everyone)
        let post = await postEvent(s)
        #expect(s.bob.answer(post, .going, agree: false))
        await s.deliver()
        #expect(s.ada.event(post)?.going == [])
        #expect(await s.bob.myRecords(.rsvp, in: s.scope).isEmpty)
        #expect(s.bob.answer(post, .going), "asked again")
        await s.deliver()
        #expect(s.ada.event(post)?.going == [s.bob.me])
    }

    // MARK: - Accepted limit: too long for one packet

    /// Spec, "Limits to accept": an event too long for one packet goes as a nudge, which says only
    /// "Ada posted"; a change too long for one packet is silent. Both still show once the phone
    /// pulls them.
    @Test func aLongEventOrChangeArrivesWithoutItsBannerAndStillShows() async throws {
        let s = await setUp(.friends)
        let title = String(repeating: "Long title ", count: 8).prefix(80).trimmingCharacters(in: .whitespaces)
        let place = String(repeating: "A very long place name ", count: 6).prefix(120).trimmingCharacters(in: .whitespaces)
        let details = try #require(EventDetails.valid(title: title, start: Self.start, end: Self.end, place: place))
        let post = s.ada.postEvent(details.title, start: details.start, end: details.end, place: place,
                                   text: "Bring a dish")
        await s.deliver()
        let posted = try await record(post, on: s.ada)
        #expect(!s.world.fabric.travelsInline(posted))
        #expect(s.bob.notification(for: posted) == .banner(title: "Ada posted", body: ""))
        #expect(s.bob.event(post)?.details == details)

        s.bob.answer(post, .going)
        await s.deliver()
        var later = details
        later.start += 3600
        later.end = later.end.map { $0 + 3600 }
        s.ada.editEvent(post, to: later)
        await s.deliver()
        let change = try #require(await s.ada.newestRecord(.eventEdit, in: s.scope))
        #expect(!s.world.fabric.travelsInline(change))
        #expect(s.bob.notification(for: change) == .silent)
        #expect(s.bob.event(post)?.details == later)
        #expect(s.bob.event(post)?.changedSinceMyAnswer == true)
    }

    // MARK: - Large public group: who hears first

    /// `Interest`: an answer goes to the host first, and a change to everyone going. With two
    /// people going (the shrunk limit seeds two), both have the change before any reconciliation,
    /// and the host has each answer; the strangers get it by reconciliation.
    @Test func inALargeGroupAnswersReachTheHostAndChangesReachThoseGoingFirst() async throws {
        let s = await setUp(.largePublicGroup)
        let post = await postEvent(s)
        s.bob.answer(post, .going)
        await s.world.settle()
        #expect(s.ada.event(post)?.going.contains(s.bob.me) == true, "the host has it before reconciling")
        s.cal.answer(post, .going)
        await s.world.settle()
        #expect(s.ada.event(post)?.going.contains(s.cal.me) == true, "the host has it before reconciling")
        await s.deliver()
        s.ada.editEvent(post, to: Self.moved)
        await s.world.settle()
        let change = try #require(await s.ada.newestRecord(.eventEdit, in: s.scope))
        #expect(s.bob.event(post)?.details == Self.moved, "Bob is going: seeded")
        #expect(s.cal.event(post)?.details == Self.moved, "Cal is going: seeded")
        #expect(s.world.fabric.sent(of: change.id, from: s.ada.me) <= 2, "the host sends at most its seeds")
        await s.deliver()
        for phone in s.others { #expect(phone.event(post)?.details == Self.moved, "\(phone.name)") }
    }

    // MARK: - Guards

    /// Nobody but the host can change or cancel: Bob's app offers neither. A change and a
    /// cancellation signed by him and sent straight to every other phone (as his own software
    /// could, past his app's checks) change nothing anywhere, with no banner for Cal, who is going.
    /// In Friends and Public each phone refuses them on arrival (`Authorization.mayWrite`); in a
    /// group, where any member may write, each phone stores them and the feed fold ignores them
    /// (a change counts only from the post's author). Ada's own change, judged against the same
    /// snapshot, would banner.
    @Test(arguments: Audience.allCases)
    func nobodyButTheHostCanChangeOrCancel(_ audience: Audience) async throws {
        let s = await setUp(audience)
        let post = await postEvent(s)
        s.cal.answer(post, .going)
        await s.deliver()
        #expect(s.ada.offersEventChanges(post))
        #expect(!s.bob.offersEventChanges(post))
        let at = s.bob.wallMillis + 1_000
        let forgedChange = try #require(RecordEnvelope(try s.bob.signer.sign(
            EventEditBody(post: post, event: Self.moved, cancelled: false), kind: .eventEdit, scope: s.scope, issuedAt: at)))
        let forgedCancel = try #require(RecordEnvelope(try s.bob.signer.sign(
            EventEditBody(post: post, event: Self.details, cancelled: true), kind: .eventEdit, scope: s.scope, issuedAt: at + 1)))
        let genuine = try #require(RecordEnvelope(try s.ada.signer.sign(
            EventEditBody(post: post, event: Self.moved, cancelled: false), kind: .eventEdit, scope: s.scope, issuedAt: at)))
        let receivers = s.everyone.filter { $0 !== s.bob }
        await s.bob.mesh.deliver(forgedChange, receivers.map(\.me))
        await s.bob.mesh.deliver(forgedCancel, receivers.map(\.me))
        await s.deliver()
        #expect(s.world.fabric.sent(of: forgedChange.id, from: s.bob.me) >= receivers.count, "it left Bob's phone")
        #expect(s.world.fabric.sent(of: forgedCancel.id, from: s.bob.me) >= receivers.count, "it left Bob's phone")
        let anyMemberWrites = audience != .friends && audience != .everyone
        for phone in receivers {
            for forged in [forgedChange, forgedCancel] {
                let stored = try await phone.recordStore.record(forged.id) != nil
                #expect(stored == anyMemberWrites,
                        "\(phone.name): \(anyMemberWrites ? "stored, for the fold to ignore" : "refused on arrival")")
            }
        }
        for phone in s.everyone {
            #expect(phone.event(post)?.details == Self.details, "\(phone.name)")
            #expect(phone.event(post)?.cancelled == false, "\(phone.name)")
        }
        #expect(s.cal.notification(for: forgedChange) == .silent)
        #expect(s.cal.notification(for: forgedCancel) == .silent)
        #expect(s.cal.notification(for: genuine) != .silent, "not vacuous: the host's change would banner")
    }

    /// Guard: one "going" costs what a reaction costs. Outside the large group that is one
    /// delivery to each other phone that can see the event, and no pulls; in the large group the
    /// answerer sends at most its seeds (2) and every other phone forwards at most 1, as for a
    /// reaction.
    @Test(arguments: Audience.allCases)
    func costGuardOneGoingCostsWhatAReactionCosts(_ audience: Audience) async throws {
        let s = await setUp(audience)
        let post = await postEvent(s)
        func cost(_ action: () -> Void) async -> (deliveries: Int, pulls: Int) {
            let before = (s.world.totalDeliveries, s.world.totalPulls)
            action()
            await s.deliver()
            return (s.world.totalDeliveries - before.0, s.world.totalPulls - before.1)
        }
        let reacting = await cost { s.bob.react(on: post, "👍") }
        let answering = await cost { s.bob.answer(post, .going) }
        for phone in s.everyone { #expect(phone.event(post)?.going == [s.bob.me], "\(phone.name)") }
        let reaction = try #require(await s.bob.newestRecord(.reaction, in: s.scope))
        let rsvp = try #require(await s.bob.newestRecord(.rsvp, in: s.scope))
        if audience == .largePublicGroup {
            #expect(s.world.fabric.sent(of: rsvp.id, from: s.bob.me) == s.world.fabric.sent(of: reaction.id, from: s.bob.me))
            #expect(s.world.fabric.sent(of: rsvp.id, from: s.bob.me) <= 2)
            for phone in s.everyone where phone !== s.bob {
                #expect(s.world.fabric.sent(of: rsvp.id, from: phone.me) <= 1, "\(phone.name) forwards at most 1")
            }
            // Pulls over the window (two settles and one 5-minute reconciliation interval, so at
            // most 2 timer rounds): only reconciliation's own, at most `reconcilePeers` per phone
            // per round, the same bound as for the reaction. An answer that made phones pull
            // (a nudge, a catch-up) would add to it.
            let bound = s.everyone.count * s.world.limits.reconcilePeers * 2
            #expect(reacting.pulls <= bound, "reaction: \(reacting.pulls) pulls")
            #expect(answering.pulls <= bound, "going: \(answering.pulls) pulls")
        } else {
            #expect(answering.deliveries == reacting.deliveries)
            #expect(answering.deliveries == s.everyone.count - 1, "one to each other phone")
            #expect(answering.pulls == 0)
        }
    }
}

import Foundation
import SocialNotify   // HiddenWords, for the hidden-words tests
import Testing
@testable import SocialKernel

/// How `FeedFold` turns posts with an event, `rsvp` and `eventEdit` records into `FeedItem.event`.
///
/// The promise: every phone that holds the same records shows the same details, the same names
/// going and not, and whether the event is cancelled, whatever order the records arrived in; only
/// the host can change or cancel; and my own last answer is the one that counts.
///
/// Matrix (rows are the dimensions, each value tested at least once; "none" marks no case):
///
/// | Dimension                  | Values tested                                                         |
/// |----------------------------|-----------------------------------------------------------------------|
/// | post's event               | valid; invalid (5 kinds) with text, with only a photo, with nothing   |
/// | post's photos              | valid with invalid event; invalid with valid event and no text        |
/// | answer author              | me, someone else, the host                                            |
/// | answer sequence            | going; cantGo; going then cantGo; going then none; ties on issuedAt   |
/// | answer arrival             | before its post; every order of a set; retracted latest              |
/// | answer placement           | its post's scope; another scope; a post with no event; unknown answer |
/// | edit author                | host; a group member (change, cancel); a stranger in a group          |
/// | edit sequence              | one; two in either order; ties on issuedAt; cancel then un-cancel     |
/// | edit validity              | valid; invalid change; invalid cancel                                 |
/// | edit placement             | its post's scope; another scope; before its post; post with no event  |
/// | edit retracted             | the latest by the host, so the earlier stands; a cancellation (stays  |
/// |                            | cancelled); a forged cancellation                                     |
/// | changedSinceMyAnswer       | change of start, end, place after my going; title only; before my     |
/// |                            | going; my cantGo; the host; no edits; cancel with no change; issued   |
/// |                            | before my going but delivered after it, and delivered before it       |
/// | hidden words               | title, place, edited title; mine stay; none                           |
/// | time zone / clock change   | an edited event's end of day over a DST change (`upcoming`)           |
///
/// What this does not model: delivery (records are handed to the fold directly), blocking and bans
/// (filtered before the fold), and `canRead` beyond "everything readable".
@Suite struct EventFoldTests {
    let me = Signer.ephemeral()
    let host = Signer.ephemeral()
    let bob = Signer.ephemeral()
    let cy = Signer.ephemeral()

    var friends: Scope { .circle(FriendsCircle.id(of: host.identity)) }
    let group: Scope = .circle(CircleID.random())

    let picnic = EventDetails(title: "Picnic", start: 1_000_000, end: 1_010_000, place: "Elm St garden")

    // MARK: Helpers

    func env<Body: Codable & Equatable & Sendable>(
        _ signer: Signer, _ kind: RecordKind, _ body: Body, _ scope: Scope, at: UInt64
    ) throws -> RecordEnvelope {
        try #require(RecordEnvelope(signer.sign(body, kind: kind, scope: scope, issuedAt: at)))
    }

    func eventPost(_ signer: Signer? = nil, text: String = "Bring cups", event: EventDetails? = nil,
                   media: [MediaItem] = [], scope: Scope? = nil, at: UInt64 = 10) throws -> RecordEnvelope {
        try env(signer ?? host, .post, PostBody(text: text, media: media, event: event ?? picnic), scope ?? friends, at: at)
    }

    func answer(_ signer: Signer, _ post: RecordEnvelope, _ answer: RSVPBody.Answer, at: UInt64,
                scope: Scope? = nil) throws -> RecordEnvelope {
        try env(signer, .rsvp, RSVPBody(post: post.id, answer: answer), scope ?? post.scope, at: at)
    }

    func edit(_ signer: Signer, _ post: RecordEnvelope, _ details: EventDetails, cancelled: Bool = false,
              at: UInt64, scope: Scope? = nil) throws -> RecordEnvelope {
        try env(signer, .eventEdit, EventEditBody(post: post.id, event: details, cancelled: cancelled),
                scope ?? post.scope, at: at)
    }

    /// A change by the host.
    func edit(_ post: RecordEnvelope, _ details: EventDetails, cancelled: Bool = false,
              at: UInt64, scope: Scope? = nil) throws -> RecordEnvelope {
        try edit(host, post, details, cancelled: cancelled, at: at, scope: scope)
    }

    func retract(_ signer: Signer, _ target: RecordEnvelope, at: UInt64) throws -> RecordEnvelope {
        try env(signer, .retract, RetractBody(target: target.id), target.scope, at: at)
    }

    /// Everything received at its own issuedAt unless `received` says otherwise.
    func fold(_ records: [RecordEnvelope], me reader: Signer? = nil, received: [RecordID: UInt64] = [:]) -> [FeedItem] {
        FeedFold.items(me: (reader ?? me).identity,
                       records: records.map { ($0, receivedAt: received[$0.id] ?? $0.issuedAt) },
                       canRead: { _ in true })
    }

    /// The one post's event, failing (not trapping) when there is no post or no event.
    func event(_ records: [RecordEnvelope], me reader: Signer? = nil,
               received: [RecordID: UInt64] = [:]) throws -> FeedEvent {
        let items = fold(records, me: reader, received: received)
        #expect(items.count == 1)
        let item = try #require(items.first)
        return try #require(item.event)
    }

    func photo(_ seed: UInt8) -> MediaItem {
        MediaItem(w: 40, h: 30, ph: Data([seed, 1, 2]), tiers: [
            MediaTier(name: "thumb", hash: Data(repeating: seed, count: 32), size: 100, type: MediaTier.jpeg),
        ])
    }

    func brokenPhoto() -> MediaItem {
        MediaItem(w: 40, h: 30, ph: Data([1]), tiers: [
            MediaTier(name: "thumb", hash: Data(repeating: 1, count: 31), size: 100, type: MediaTier.jpeg),
        ])
    }

    /// Every ordering of `records` (Heap's algorithm). Keep `records` short: n! orderings.
    func permutations(_ records: [RecordEnvelope]) -> [[RecordEnvelope]] {
        var result: [[RecordEnvelope]] = []
        var a = records
        func generate(_ k: Int) {
            if k <= 1 { result.append(a); return }
            for i in 0..<k {
                generate(k - 1)
                a.swapAt(k % 2 == 0 ? i : 0, k - 1)
            }
        }
        generate(a.count)
        return result
    }

    // MARK: The post's event

    @Test func anEventPostCarriesItsDetailsWithNoAnswers() throws {
        let p = try eventPost()
        let items = fold([p])
        #expect(items.count == 1)
        #expect(items.first?.text == "Bring cups")
        #expect(items.first?.event == FeedEvent(details: picnic))
    }

    @Test func anEventPostMayHaveNoText() throws {
        let p = try eventPost(text: "")
        #expect(try event([p]).details == picnic)
    }

    @Test func anOrdinaryPostHasNoEvent() throws {
        let p = try env(host, .post, PostBody(text: "hello"), friends, at: 10)
        #expect(fold([p]).map(\.event) == [nil])
    }

    static let invalidEvents: [EventDetails] = [
        EventDetails(title: " Picnic", start: 100),                           // untrimmed title
        EventDetails(title: "Picnic", start: 100, place: ""),                 // empty place
        EventDetails(title: "Picnic", start: 100, end: 100),                  // end not after start
        EventDetails(title: String(repeating: "a", count: 81), start: 100),   // title too long
        EventDetails(title: "Pic\nnic", start: 100),                          // control character
    ]

    @Test(arguments: EventFoldTests.invalidEvents)
    func anInvalidEventWithTextShowsTheTextAlone(_ bad: EventDetails) throws {
        let p = try eventPost(text: "Still worth reading", event: bad)
        let items = fold([p])
        #expect(items.map(\.text) == ["Still worth reading"])
        #expect(items.map(\.event) == [nil])
    }

    @Test(arguments: EventFoldTests.invalidEvents)
    func anInvalidEventWithNothingElseIsDropped(_ bad: EventDetails) throws {
        let p = try eventPost(text: "  ", event: bad)
        let fine = try eventPost(text: "", at: 5)
        #expect(fold([p, fine]).map(\.id) == [fine.id])
    }

    @Test func anInvalidEventWithAValidPhotoShowsThePhoto() throws {
        let p = try eventPost(text: "", event: EventDetails(title: "", start: 1), media: [photo(1)])
        let items = fold([p])
        #expect(items.map(\.media) == [[photo(1)]])
        #expect(items.map(\.event) == [nil])
    }

    @Test func aValidEventWithBrokenPhotosAndNoTextShowsTheEvent() throws {
        let p = try eventPost(text: "", media: [brokenPhoto()])
        let items = fold([p])
        #expect(items.map(\.media) == [[]])
        #expect(items.first?.event?.details == picnic)
    }

    // MARK: Answers

    @Test func goingAndCantGoAreListedByWhenTheyAnswered() throws {
        let p = try eventPost()
        let records = [
            p,
            try answer(cy, p, .going, at: 30),
            try answer(bob, p, .going, at: 20),
            try answer(me, p, .cantGo, at: 25),
            try answer(host, p, .cantGo, at: 15),
        ]
        let e = try event(records)
        #expect(e.going == [bob.identity, cy.identity])
        #expect(e.cantGo == [host.identity, me.identity])
        #expect(e.myAnswer == .cantGo)
    }

    @Test func answersAtTheSameTimeAreListedByRecordID() throws {
        let p = try eventPost()
        let bobs = try answer(bob, p, .going, at: 20)
        let cys = try answer(cy, p, .going, at: 20)
        let expected = [(bobs.id, bob.identity), (cys.id, cy.identity)].sorted { $0.0 < $1.0 }.map(\.1)
        #expect(try event([p, cys, bobs]).going == expected)
        #expect(try event([p, bobs, cys]).going == expected)
    }

    @Test func iHaveNotAnsweredUntilIDo() throws {
        let p = try eventPost()
        #expect(try event([p, try answer(bob, p, .going, at: 20)]).myAnswer == RSVPBody.Answer.none)
        #expect(try event([p, try answer(me, p, .going, at: 20)]).myAnswer == .going)
    }

    @Test func theHostIsNotCountedUnlessTheyAnswer() throws {
        let p = try eventPost()
        #expect(try event([p]).going.isEmpty)
        let e = try event([p, try answer(host, p, .going, at: 20)], me: host)
        #expect(e.going == [host.identity])
        #expect(e.myAnswer == .going)
    }

    /// Review focus 3: answer, change my mind, take it back. The last answer wins, once, whatever
    /// order the records reach the other phone in.
    @Test func myLastAnswerWinsOnceInEveryArrivalOrder() throws {
        let p = try eventPost()
        let going = try answer(me, p, .going, at: 20)
        let cant = try answer(me, p, .cantGo, at: 21)
        let back = try answer(me, p, .none, at: 22)
        for order in permutations([p, going, cant, back]) {
            for reader in [me, host] {
                let e = try event(order, me: reader)
                #expect(e.going.isEmpty)
                #expect(e.cantGo.isEmpty)
                #expect(e.myAnswer == RSVPBody.Answer.none)
            }
        }
        for order in permutations([p, going, cant]) {
            let e = try event(order)
            #expect(e.going.isEmpty)
            #expect(e.cantGo == [me.identity])
            #expect(e.myAnswer == .cantGo)
        }
        // Changed my mind back: counted once, not twice.
        let again = try answer(me, p, .going, at: 23)
        for order in permutations([p, going, cant, again]) {
            let e = try event(order)
            #expect(e.going == [me.identity])
            #expect(e.cantGo.isEmpty)
        }
    }

    @Test func answersAtTheSameTimeByOnePersonGoToTheLargerID() throws {
        let p = try eventPost()
        let going = try answer(bob, p, .going, at: 20)
        let cant = try answer(bob, p, .cantGo, at: 20)
        let winner: RSVPBody.Answer = going.id > cant.id ? .going : .cantGo
        for order in permutations([p, going, cant]) {
            let e = try event(order, me: bob)
            #expect(e.myAnswer == winner)
            #expect(e.going.count + e.cantGo.count == 1)
        }
    }

    @Test func anAnswerArrivingBeforeItsPostCountsOnceThePostArrives() throws {
        let p = try eventPost(at: 10)
        let early = try answer(bob, p, .going, at: 8)
        #expect(fold([early]).isEmpty)
        #expect(try event([early, p]).going == [bob.identity])
    }

    @Test func anAnswerInAnotherScopeIsIgnored() throws {
        let p = try eventPost()
        let elsewhere = try answer(bob, p, .going, at: 20, scope: .publicLog(bob.identity))
        #expect(try event([p, elsewhere]).going.isEmpty)
    }

    @Test func anAnswerToAPostWithNoEventIsIgnored() throws {
        let plain = try env(host, .post, PostBody(text: "hello"), friends, at: 10)
        let items = fold([plain, try answer(bob, plain, .going, at: 20)])
        #expect(items.map(\.event) == [nil])
    }

    @Test func anAnswerThatDoesNotDecodeLeavesTheEarlierOneStanding() throws {
        struct Unknown: Codable, Equatable, Sendable { var post: RecordID; var answer: String }
        let p = try eventPost()
        let going = try answer(bob, p, .going, at: 20)
        let maybe = try env(bob, .rsvp, Unknown(post: p.id, answer: "maybe"), p.scope, at: 21)
        #expect(try event([p, going, maybe]).going == [bob.identity])
    }

    @Test func retractingMyLatestAnswerLeavesTheEarlierOne() throws {
        let p = try eventPost()
        let going = try answer(me, p, .going, at: 20)
        let cant = try answer(me, p, .cantGo, at: 21)
        let e = try event([p, going, cant, try retract(me, cant, at: 22)])
        #expect(e.myAnswer == .going)
        #expect(e.going == [me.identity])
    }

    // MARK: Changes

    @Test func theHostsChangeReplacesTheDetails() throws {
        let p = try eventPost()
        let moved = EventDetails(title: "Picnic, moved", start: 2_000_000, place: "The pier")
        let e = try event([p, try edit(p, moved, at: 20)])
        #expect(e.details == moved)
        #expect(!e.cancelled)
    }

    /// Review focus 1: a change that arrives before its event, and two changes out of order. Every
    /// phone, whatever order it got them in, ends on the latest change.
    @Test func everyArrivalOrderEndsOnTheLatestChange() throws {
        let p = try eventPost(at: 10)
        let first = EventDetails(title: "Picnic", start: 1_100_000, place: "Elm St garden")
        let second = EventDetails(title: "Picnic", start: 1_200_000, place: "The pier")
        let one = try edit(p, first, at: 20)
        let two = try edit(p, second, at: 30)
        let going = try answer(bob, p, .going, at: 15)
        for order in permutations([p, one, two, going]) {
            for reader in [me, host, bob] {
                let e = try event(order, me: reader)
                #expect(e.details == second)
                #expect(e.going == [bob.identity])
            }
        }
    }

    @Test func aChangeArrivingBeforeItsEventTakesEffectWhenTheEventArrives() throws {
        let p = try eventPost(at: 10)
        let moved = EventDetails(title: "Picnic", start: 3_000_000)
        let early = try edit(p, moved, at: 9)   // the host's clock slipped back, too
        #expect(fold([early]).isEmpty)
        #expect(try event([early, p]).details == moved)
    }

    @Test func changesAtTheSameTimeGoToTheLargerID() throws {
        let p = try eventPost()
        let a = try edit(p, EventDetails(title: "A", start: 1), at: 20)
        let b = try edit(p, EventDetails(title: "B", start: 2), at: 20)
        let winner = a.id > b.id ? "A" : "B"
        for order in permutations([p, a, b]) {
            #expect(try event(order).details.title == winner)
        }
    }

    /// Review focus 2: a change or a cancellation by anyone but the host is ignored, even in a
    /// group, where any member may store one.
    @Test(arguments: [false, true])
    func aChangeByAnyoneButTheHostIsIgnored(cancelled: Bool) throws {
        let p = try eventPost(scope: group)
        let forged = try edit(bob, p, EventDetails(title: "Not happening", start: 5), cancelled: cancelled, at: 20)
        let stranger = try edit(cy, p, EventDetails(title: "Elsewhere", start: 6), cancelled: cancelled, at: 21)
        for reader in [me, host, bob] {
            let e = try event([p, forged, stranger], me: reader)
            #expect(e.details == picnic)
            #expect(!e.cancelled)
            #expect(!e.changedSinceMyAnswer)
        }
    }

    @Test func aChangeInAnotherScopeIsIgnored() throws {
        let p = try eventPost()
        let elsewhere = try edit(p, EventDetails(title: "Moved", start: 5), cancelled: true, at: 20,
                                 scope: .publicLog(host.identity))
        let e = try event([p, elsewhere])
        #expect(e.details == picnic)
        #expect(!e.cancelled)
    }

    @Test func aChangeToAPostWithNoEventIsIgnored() throws {
        let plain = try env(host, .post, PostBody(text: "hello"), friends, at: 10)
        let items = fold([plain, try edit(plain, picnic, at: 20)])
        #expect(items.map(\.event) == [nil])
        let badEvent = try eventPost(text: "words", event: EventDetails(title: "", start: 1))
        let items2 = fold([badEvent, try edit(badEvent, picnic, at: 20)])
        #expect(items2.map(\.event) == [nil])
    }

    @Test func cancellingIsFinal() throws {
        let p = try eventPost()
        let cancel = try edit(p, picnic, cancelled: true, at: 20)
        let laterChange = EventDetails(title: "Picnic", start: 4_000_000)
        let uncancel = try edit(p, laterChange, at: 30)
        for order in permutations([p, cancel, uncancel]) {
            let e = try event(order)
            #expect(e.cancelled)
            #expect(e.details == laterChange)
        }
    }

    @Test(arguments: EventFoldTests.invalidEvents)
    func anInvalidChangeIsIgnoredEvenIfItCancels(_ bad: EventDetails) throws {
        let p = try eventPost()
        let good = EventDetails(title: "Picnic", start: 1_500_000)
        let e = try event([p, try edit(p, good, at: 20), try edit(p, bad, cancelled: true, at: 30)])
        #expect(e.details == good)
        #expect(!e.cancelled)
    }

    @Test func retractingTheLatestChangeLeavesTheEarlierOne() throws {
        let p = try eventPost()
        let first = EventDetails(title: "Picnic", start: 1_100_000)
        let one = try edit(p, first, at: 20)
        let two = try edit(p, EventDetails(title: "Picnic", start: 1_200_000), at: 30)
        #expect(try event([p, one, two, try retract(host, two, at: 40)]).details == first)
    }

    /// Cancelling is final: the host retracting the cancelling change does not bring the event
    /// back, in any arrival order. The retracted change's details no longer count.
    @Test func retractingACancellationDoesNotUncancel() throws {
        let p = try eventPost()
        let moved = EventDetails(title: "Picnic", start: 1_100_000)
        let earlier = try edit(p, moved, at: 15)
        let cancel = try edit(p, EventDetails(title: "Picnic", start: 1_200_000), cancelled: true, at: 20)
        let undo = try retract(host, cancel, at: 30)
        for order in permutations([p, earlier, cancel, undo]) {
            let e = try event(order)
            #expect(e.cancelled)
            #expect(e.details == moved)
        }
    }

    /// Only the host's own cancellation counts, retracted or not.
    @Test func aRetractedForgedCancellationStillDoesNothing() throws {
        let p = try eventPost(scope: group)
        let forged = try edit(bob, p, picnic, cancelled: true, at: 20)
        let e = try event([p, forged, try retract(bob, forged, at: 30)])
        #expect(!e.cancelled)
    }

    // MARK: changedSinceMyAnswer

    @Test(arguments: [
        EventDetails(title: "Picnic", start: 1_000_500, end: 1_010_000, place: "Elm St garden"),   // start
        EventDetails(title: "Picnic", start: 1_000_000, end: 1_020_000, place: "Elm St garden"),   // end
        EventDetails(title: "Picnic", start: 1_000_000, place: "Elm St garden"),                   // end removed
        EventDetails(title: "Picnic", start: 1_000_000, end: 1_010_000, place: "The pier"),        // place
        EventDetails(title: "Picnic", start: 1_000_000, end: 1_010_000),                           // place removed
    ])
    func aChangeOfTimeOrPlaceAfterMyGoingIsFlagged(_ changed: EventDetails) throws {
        let p = try eventPost()
        let going = try answer(me, p, .going, at: 20)
        let change = try edit(p, changed, at: 30)
        for order in permutations([p, going, change]) {
            #expect(try event(order).changedSinceMyAnswer)
        }
        // Not for someone who never said they were going, nor for the host.
        #expect(try !event([p, going, change], me: bob).changedSinceMyAnswer)
        #expect(try !event([p, going, change, try answer(host, p, .going, at: 21)], me: host).changedSinceMyAnswer)
    }

    @Test func aNewTitleAloneIsNotFlagged() throws {
        let p = try eventPost()
        var renamed = picnic
        renamed.title = "Potluck"
        let e = try event([p, try answer(me, p, .going, at: 20), try edit(p, renamed, at: 30)])
        #expect(e.details == renamed)
        #expect(!e.changedSinceMyAnswer)
    }

    @Test func aChangeBeforeMyGoingIsNotFlagged() throws {
        let p = try eventPost()
        let moved = EventDetails(title: "Picnic", start: 2_000_000)
        #expect(try !event([p, try edit(p, moved, at: 20), try answer(me, p, .going, at: 30)]).changedSinceMyAnswer)
        // A later title-only change does not bring back the earlier time change.
        var renamed = moved
        renamed.title = "Potluck"
        let records = [p, try edit(p, moved, at: 20), try answer(me, p, .going, at: 30), try edit(p, renamed, at: 40)]
        #expect(try !event(records).changedSinceMyAnswer)
    }

    /// The spec's failure case: the host moved the time offline (issued at 25), I said I was going
    /// at 30 having seen the old time, and the change reached my phone at 40. I am told.
    @Test func aChangeMadeBeforeMyGoingButDeliveredAfterIsFlagged() throws {
        let p = try eventPost()
        let change = try edit(p, EventDetails(title: "Picnic", start: 2_000_000), at: 25)
        let going = try answer(me, p, .going, at: 30)
        #expect(try event([p, change, going], received: [change.id: 40]).changedSinceMyAnswer)
        // Delivered before my answer, I had seen it: not flagged.
        #expect(try !event([p, change, going], received: [change.id: 28]).changedSinceMyAnswer)
        // A late title-only change is still not a change of time or place.
        var renamed = picnic
        renamed.title = "Potluck"
        let rename = try edit(p, renamed, at: 25)
        #expect(try !event([p, rename, going], received: [rename.id: 40]).changedSinceMyAnswer)
    }

    @Test func aChangeIsNotFlaggedWhenICantGo() throws {
        let p = try eventPost()
        let records = [p, try answer(me, p, .cantGo, at: 20), try edit(p, EventDetails(title: "Picnic", start: 5), at: 30)]
        #expect(try !event(records).changedSinceMyAnswer)
    }

    @Test func goingAgainAfterTheChangeClearsTheFlag() throws {
        let p = try eventPost()
        let records = [
            p, try answer(me, p, .going, at: 20), try edit(p, EventDetails(title: "Picnic", start: 5), at: 30),
            try answer(me, p, .none, at: 40), try answer(me, p, .going, at: 50),
        ]
        #expect(try !event(records).changedSinceMyAnswer)
    }

    @Test func aCancellationWithTheSameDetailsIsNotAChange() throws {
        let p = try eventPost()
        let e = try event([p, try answer(me, p, .going, at: 20), try edit(p, picnic, cancelled: true, at: 30)])
        #expect(e.cancelled)
        #expect(!e.changedSinceMyAnswer)
    }

    @Test func aForgedChangeIsNotFlagged() throws {
        let p = try eventPost(scope: group)
        let records = [p, try answer(me, p, .going, at: 20), try edit(bob, p, EventDetails(title: "Picnic", start: 5), at: 30)]
        #expect(try !event(records).changedSinceMyAnswer)
    }

    // MARK: Hidden words

    @Test func hiddenWordsLookInTheTitleAndPlace() throws {
        let byTitle = try eventPost(text: "", event: EventDetails(title: "Crypto meetup", start: 1), at: 30)
        let byPlace = try eventPost(text: "", event: EventDetails(title: "Drinks", start: 1, place: "Crypto bar"), at: 20)
        let clean = try eventPost(text: "", event: EventDetails(title: "Drinks", start: 1, place: "Pub"), at: 10)
        let items = fold([byTitle, byPlace, clean])
        #expect(FeedFold.hiding(HiddenWords(["crypto"]), me: me.identity, in: items).map(\.id) == [clean.id])
        // My own stay.
        #expect(FeedFold.hiding(HiddenWords(["crypto"]), me: host.identity, in: items).count == 3)
    }

    @Test func hiddenWordsLookInTheChangedTitle() throws {
        let p = try eventPost(text: "")
        let renamed = try edit(p, EventDetails(title: "Crypto picnic", start: 1), at: 20)
        let items = fold([p, renamed])
        #expect(FeedFold.hiding(HiddenWords(["crypto"]), me: me.identity, in: items).isEmpty)
        #expect(FeedFold.hiding(HiddenWords(["crypto"]), me: me.identity, in: fold([p])).count == 1)
    }

    // MARK: Time zones (review focus 4, where the fold's result meets `over(in:)`)

    /// The host in Tokyo moves an event with no end to the day London's clocks go forward. A phone
    /// in London lists it until London's midnight, 23 hours after the day began, not 24.
    @Test func aChangedEventWithNoEndIsOverAtMyMidnightOnAClockChangeDay() throws {
        var london = Calendar(identifier: .gregorian)
        london.timeZone = try #require(TimeZone(identifier: "Europe/London"))
        let dayStart = try #require(london.date(from: DateComponents(year: 2026, month: 3, day: 29)))
        let start = UInt64(dayStart.timeIntervalSince1970) + 10 * 3_600   // 10:00 BST is 09:00 UTC
        let p = try eventPost()
        let moved = try edit(p, EventDetails(title: "Picnic", start: start), at: 20)
        let items = fold([p, moved])
        let midnight = dayStart.addingTimeInterval(23 * 3_600)
        #expect(FeedFold.upcoming(in: items, now: midnight.addingTimeInterval(-1), calendar: london).count == 1)
        #expect(FeedFold.upcoming(in: items, now: midnight, calendar: london).isEmpty)
    }
}

import Foundation
import Testing
@testable import SocialKernel

/// The rules of an event's details, its records' wire format, and which events are coming up.
@Suite struct EventRulesTests {
    // MARK: Helpers

    func calendar(_ zone: String) throws -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: zone))
        return calendar
    }

    /// Unix seconds of a wall-clock time in `calendar`.
    func seconds(_ calendar: Calendar, _ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) throws -> UInt64 {
        let date = try #require(calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)))
        return UInt64(date.timeIntervalSince1970)
    }

    func date(_ seconds: UInt64) -> Date { Date(timeIntervalSince1970: TimeInterval(seconds)) }

    func recordID(_ byte: UInt8) -> RecordID { RecordID(unchecked: Data(repeating: byte, count: RecordID.length)) }

    // MARK: valid

    @Test func validTrimsTitleAndPlace() throws {
        let details = try #require(EventDetails.valid(title: "  Picnic \n", start: 100, end: 200, place: "\t The park  "))
        #expect(details == EventDetails(title: "Picnic", start: 100, end: 200, place: "The park"))
    }

    @Test func anEmptyPlaceBecomesNil() throws {
        #expect(try #require(EventDetails.valid(title: "Picnic", start: 100, end: nil, place: "")).place == nil)
        #expect(try #require(EventDetails.valid(title: "Picnic", start: 100, end: nil, place: "  \n ")).place == nil)
        #expect(try #require(EventDetails.valid(title: "Picnic", start: 100, end: nil, place: nil)).place == nil)
    }

    @Test func titleIsOneToEightyCharacters() {
        let eighty = String(repeating: "a", count: 80)
        #expect(EventDetails.valid(title: "a", start: 1, end: nil, place: nil) != nil)
        #expect(EventDetails.valid(title: eighty, start: 1, end: nil, place: nil) != nil)
        #expect(EventDetails.valid(title: eighty + "a", start: 1, end: nil, place: nil) == nil)
        #expect(EventDetails.valid(title: "", start: 1, end: nil, place: nil) == nil)
        #expect(EventDetails.valid(title: "   ", start: 1, end: nil, place: nil) == nil)
        // Characters, not bytes or scalars: 80 family emoji fit.
        let families = String(repeating: "👨‍👩‍👧", count: 80)
        #expect(EventDetails.valid(title: families, start: 1, end: nil, place: nil) != nil)
        #expect(EventDetails.valid(title: families + "👨‍👩‍👧", start: 1, end: nil, place: nil) == nil)
        // Trimming comes before counting.
        #expect(EventDetails.valid(title: "  " + eighty + "  ", start: 1, end: nil, place: nil) != nil)
    }

    @Test func placeIsOneToOneHundredTwentyCharacters() {
        let max = String(repeating: "p", count: 120)
        #expect(EventDetails.valid(title: "T", start: 1, end: nil, place: "p")?.place == "p")
        #expect(EventDetails.valid(title: "T", start: 1, end: nil, place: max)?.place == max)
        #expect(EventDetails.valid(title: "T", start: 1, end: nil, place: max + "p") == nil)
    }

    @Test func controlCharactersAreRefused() {
        #expect(EventDetails.valid(title: "Pic\u{0}nic", start: 1, end: nil, place: nil) == nil)
        #expect(EventDetails.valid(title: "Pic\nnic", start: 1, end: nil, place: nil) == nil)
        #expect(EventDetails.valid(title: "Pic\u{7F}nic", start: 1, end: nil, place: nil) == nil)
        #expect(EventDetails.valid(title: "Picnic", start: 1, end: nil, place: "Park\u{1B}") == nil)
        #expect(EventDetails.valid(title: "Picnic", start: 1, end: nil, place: "Main\nStreet") == nil)
        // A zero-width joiner (Cf) is not a control character.
        #expect(EventDetails.valid(title: "Pic\u{200D}nic", start: 1, end: nil, place: "Pa\u{200C}rk") != nil)
    }

    @Test func endMustBeAfterStart() {
        #expect(EventDetails.valid(title: "T", start: 100, end: 101, place: nil)?.end == 101)
        #expect(EventDetails.valid(title: "T", start: 100, end: 100, place: nil) == nil)
        #expect(EventDetails.valid(title: "T", start: 100, end: 99, place: nil) == nil)
        #expect(EventDetails.valid(title: "T", start: 100, end: nil, place: nil)?.end == nil)
    }

    @Test func timesAreAtMostTheEndOfTheYear9999() {
        let latest: UInt64 = 253_402_300_799   // 9999-12-31 23:59:59 UTC
        #expect(EventDetails.latestTime == latest)
        #expect(EventDetails.valid(title: "T", start: latest, end: nil, place: nil) != nil)
        #expect(EventDetails.valid(title: "T", start: latest + 1, end: nil, place: nil) == nil)
        #expect(EventDetails.valid(title: "T", start: .max, end: nil, place: nil) == nil)
        #expect(EventDetails.valid(title: "T", start: latest - 1, end: latest, place: nil)?.end == latest)
        #expect(EventDetails.valid(title: "T", start: latest - 1, end: latest + 1, place: nil) == nil)
        #expect(EventDetails.valid(title: "T", start: latest, end: .max, place: nil) == nil)
        // What another phone sent is held to the same bound.
        #expect(EventDetails(title: "T", start: latest).isValid)
        #expect(!EventDetails(title: "T", start: latest + 1).isValid)
        #expect(!EventDetails(title: "T", start: latest - 1, end: latest + 1).isValid)
    }

    @Test func anEventLastsAtMostThirtyOneDays() {
        let month: UInt64 = 31 * 86_400
        #expect(EventDetails.longestDuration == month)
        #expect(EventDetails.valid(title: "T", start: 100, end: 100 + month, place: nil)?.end == 100 + month)
        #expect(EventDetails.valid(title: "T", start: 100, end: 100 + month + 1, place: nil) == nil)
        #expect(EventDetails(title: "T", start: 100, end: 100 + month).isValid)
        #expect(!EventDetails(title: "T", start: 100, end: 100 + month + 1).isValid)
    }

    // MARK: isValid

    @Test func isValidAcceptsWhatValidGives() throws {
        let details = try #require(EventDetails.valid(title: " Picnic ", start: 100, end: 200, place: " Park "))
        #expect(details.isValid)
        #expect(EventDetails(title: "Picnic", start: 100).isValid)
    }

    @Test func isValidRefusesWhatValidWouldChangeOrRefuse() {
        #expect(!EventDetails(title: " Picnic", start: 100).isValid)
        #expect(!EventDetails(title: "Picnic", start: 100, place: "Park ").isValid)
        #expect(!EventDetails(title: "Picnic", start: 100, place: "").isValid)
        #expect(!EventDetails(title: "", start: 100).isValid)
        #expect(!EventDetails(title: String(repeating: "a", count: 81), start: 100).isValid)
        #expect(!EventDetails(title: "Picnic", start: 100, place: String(repeating: "p", count: 121)).isValid)
        #expect(!EventDetails(title: "Pic\u{0}nic", start: 100).isValid)
        #expect(!EventDetails(title: "Picnic", start: 100, end: 100).isValid)
        #expect(!EventDetails(title: "Picnic", start: 100, end: 50).isValid)
    }

    // MARK: over(in:)

    @Test func overIsTheEndWhenThereIsOne() throws {
        let tokyo = try calendar("Asia/Tokyo")
        let details = EventDetails(title: "T", start: 1_000, end: 5_000)
        #expect(details.over(in: tokyo) == date(5_000))
        #expect(details.over(in: try calendar("UTC")) == date(5_000))
    }

    @Test func withNoEndItIsOverAtTheStartOfTheNextDayInUTC() throws {
        let utc = try calendar("UTC")
        let start = try seconds(utc, 2026, 6, 1, 23, 30)
        let details = EventDetails(title: "T", start: start)
        #expect(details.over(in: utc) == date(try seconds(utc, 2026, 6, 2)))
    }

    @Test func withNoEndTheDayIsTheCalendarsNotUTCs() throws {
        let newYork = try calendar("America/New_York")
        let utc = try calendar("UTC")
        // 23:30 on 1 June in New York is 03:30 on 2 June in UTC.
        let start = try seconds(newYork, 2026, 6, 1, 23, 30)
        let details = EventDetails(title: "T", start: start)
        #expect(details.over(in: newYork) == date(try seconds(newYork, 2026, 6, 2)))
        #expect(details.over(in: utc) == date(try seconds(utc, 2026, 6, 3)))
        // Midnight in New York is 04:00 UTC in summer.
        #expect(details.over(in: newYork) == date(try seconds(utc, 2026, 6, 2, 4)))
    }

    @Test func aDayWhenTheClocksGoForwardIsTwentyThreeHours() throws {
        let london = try calendar("Europe/London")
        let utc = try calendar("UTC")
        // British Summer Time starts at 01:00 UTC on 29 March 2026.
        let start = try seconds(london, 2026, 3, 29, 10)
        let details = EventDetails(title: "T", start: start)
        let midnight = try seconds(london, 2026, 3, 29)
        #expect(details.over(in: london) == date(try seconds(london, 2026, 3, 30)))
        #expect(details.over(in: london).timeIntervalSince(date(midnight)) == 23 * 3_600)
        #expect(details.over(in: london) == date(try seconds(utc, 2026, 3, 29, 23)))
    }

    @Test func aDayWhenTheClocksGoBackIsTwentyFiveHours() throws {
        let london = try calendar("Europe/London")
        // British Summer Time ends at 01:00 UTC on 25 October 2026.
        let start = try seconds(london, 2026, 10, 25, 9)
        let details = EventDetails(title: "T", start: start)
        let midnight = try seconds(london, 2026, 10, 25)
        #expect(details.over(in: london).timeIntervalSince(date(midnight)) == 25 * 3_600)
    }

    @Test func anEventStartingAtMidnightLastsThatWholeDay() throws {
        let utc = try calendar("UTC")
        let start = try seconds(utc, 2026, 6, 1)
        #expect(EventDetails(title: "T", start: start).over(in: utc) == date(try seconds(utc, 2026, 6, 2)))
    }

    // MARK: Wire format

    @Test func detailsEncodeWithTheirPropertyNamesAndLeaveOutWhatIsNil() throws {
        let full = try CanonicalJSON.encode(EventDetails(title: "Picnic / tea", start: 1_781_000_000, end: 1_781_003_600, place: "Park"))
        #expect(String(decoding: full, as: UTF8.self)
            == #"{"end":1781003600,"place":"Park","start":1781000000,"title":"Picnic / tea"}"#)
        let bare = try CanonicalJSON.encode(EventDetails(title: "Picnic", start: 1_781_000_000))
        #expect(String(decoding: bare, as: UTF8.self) == #"{"start":1781000000,"title":"Picnic"}"#)
    }

    @Test func aPostWithAnEventRoundTrips() throws {
        let body = PostBody(text: "", event: EventDetails(title: "Picnic", start: 1_781_000_000, place: "Park"))
        let bytes = try CanonicalJSON.encode(body)
        #expect(String(decoding: bytes, as: UTF8.self)
            == #"{"blobs":[],"event":{"place":"Park","start":1781000000,"title":"Picnic"},"text":""}"#)
        let decoded = try JSONDecoder().decode(PostBody.self, from: bytes)
        #expect(decoded == body)
        #expect(try CanonicalJSON.encode(decoded) == bytes)
    }

    @Test func aPostWithoutAnEventKeyDecodesWithNoEvent() throws {
        let body = try JSONDecoder().decode(PostBody.self, from: Data(#"{"blobs":[],"text":"Hello"}"#.utf8))
        #expect(body.event == nil)
        #expect(body == PostBody(text: "Hello"))
    }

    @Test func rsvpEncodesItsAnswerByName() throws {
        let post = recordID(0xAB)
        let hex = String(repeating: "ab", count: 32)
        for (answer, raw) in [(RSVPBody.Answer.going, "going"), (.cantGo, "cantGo"), (.none, "none")] {
            let body = RSVPBody(post: post, answer: answer)
            let bytes = try CanonicalJSON.encode(body)
            #expect(String(decoding: bytes, as: UTF8.self) == #"{"answer":""# + raw + #"","post":""# + hex + #""}"#)
            #expect(try JSONDecoder().decode(RSVPBody.self, from: bytes) == body)
        }
    }

    @Test func anUnknownAnswerDoesNotDecode() {
        let hex = String(repeating: "ab", count: 32)
        let bytes = Data((#"{"answer":"maybe","post":""# + hex + #""}"#).utf8)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(RSVPBody.self, from: bytes) }
    }

    @Test func anEventEditRoundTrips() throws {
        let body = EventEditBody(post: recordID(1), event: EventDetails(title: "Picnic", start: 10, end: 20), cancelled: true)
        let bytes = try CanonicalJSON.encode(body)
        let hex = String(repeating: "01", count: 32)
        #expect(String(decoding: bytes, as: UTF8.self)
            == #"{"cancelled":true,"event":{"end":20,"start":10,"title":"Picnic"},"post":""# + hex + #""}"#)
        #expect(try JSONDecoder().decode(EventEditBody.self, from: bytes) == body)
    }

    @Test func theNewKindsHaveTheirNames() {
        #expect(RecordKind.rsvp.rawValue == "rsvp")
        #expect(RecordKind.eventEdit.rawValue == "eventEdit")
        #expect(RecordKind(rawValue: "rsvp") == .rsvp)
        #expect(RecordKind(rawValue: "eventEdit") == .eventEdit)
    }

    // MARK: PostBody.isValid with an event

    @Test func anEventPostMayHaveNoText() {
        let event = EventDetails(title: "Picnic", start: 100)
        #expect(PostBody.isValid(text: "", media: [], event: event, limits: .standard))
        #expect(PostBody.isValid(text: " \n ", media: [], event: event, limits: .standard))
        #expect(PostBody.isValid(text: "Bring cups", media: [], event: event, limits: .standard))
        #expect(!PostBody.isValid(text: "", media: [], event: nil, limits: .standard))
    }

    @Test func anInvalidEventMakesThePostInvalid() {
        let bad = EventDetails(title: "", start: 100)
        #expect(!PostBody.isValid(text: "", media: [], event: bad, limits: .standard))
        #expect(!PostBody.isValid(text: "Hello", media: [], event: bad, limits: .standard))
        #expect(!PostBody.isValid(text: "Hello", media: [], event: EventDetails(title: "T", start: 5, end: 5), limits: .standard))
    }

    @Test func anEventDoesNotLiftTheTextLimit() {
        let over = String(repeating: "a", count: PostBody.textLimit.upperBound + 1)
        #expect(!PostBody.isValid(text: over, media: [], event: EventDetails(title: "T", start: 1), limits: .standard))
    }

    // MARK: upcoming

    func item(_ byte: UInt8, _ event: FeedEvent?) -> FeedItem {
        let author = IdentityHash(unchecked: Data(repeating: 7, count: IdentityHash.length))
        var item = FeedItem(id: recordID(byte), author: author, scope: .circle(FriendsCircle.id(of: author)),
                            text: "", sortTime: UInt64(byte))
        item.event = event
        return item
    }

    func event(start: UInt64, end: UInt64? = nil, cancelled: Bool = false) -> FeedEvent {
        FeedEvent(details: EventDetails(title: "T", start: start, end: end), cancelled: cancelled)
    }

    @Test func upcomingIsSoonestFirstAndTiesGoByID() throws {
        let utc = try calendar("UTC")
        let now = date(try seconds(utc, 2026, 6, 1, 9))
        let day = try seconds(utc, 2026, 6, 1)
        let items = [
            item(5, event(start: day + 20 * 3_600)),
            item(3, event(start: day + 18 * 3_600)),
            item(9, event(start: day + 12 * 3_600)),
            item(1, event(start: day + 18 * 3_600)),
        ]
        #expect(FeedFold.upcoming(in: items, now: now, calendar: utc).map(\.id)
            == [recordID(9), recordID(1), recordID(3), recordID(5)])
    }

    @Test func upcomingLeavesOutPostsWithoutAnEventAndCancelledOnes() throws {
        let utc = try calendar("UTC")
        let now = date(1_000)
        let items = [item(1, nil), item(2, event(start: 5_000, cancelled: true)), item(3, event(start: 5_000))]
        #expect(FeedFold.upcoming(in: items, now: now, calendar: utc).map(\.id) == [recordID(3)])
    }

    @Test func anEventWithAnEndIsUpcomingUntilJustBeforeItsEnd() throws {
        let utc = try calendar("UTC")
        let items = [item(1, event(start: 1_000, end: 2_000))]
        // Started but not over: still listed.
        #expect(FeedFold.upcoming(in: items, now: date(1_500), calendar: utc).count == 1)
        #expect(FeedFold.upcoming(in: items, now: date(1_999), calendar: utc).count == 1)
        #expect(FeedFold.upcoming(in: items, now: date(2_000), calendar: utc).isEmpty)
        #expect(FeedFold.upcoming(in: items, now: date(2_001), calendar: utc).isEmpty)
    }

    @Test func anEventWithNoEndIsUpcomingUntilTheEndOfItsDayInMyCalendar() throws {
        let newYork = try calendar("America/New_York")
        let start = try seconds(newYork, 2026, 6, 1, 19)
        let midnight = date(try seconds(newYork, 2026, 6, 2))
        let items = [item(1, event(start: start))]
        #expect(FeedFold.upcoming(in: items, now: midnight.addingTimeInterval(-1), calendar: newYork).count == 1)
        #expect(FeedFold.upcoming(in: items, now: midnight, calendar: newYork).isEmpty)
        // 19:00 in New York is 23:00 UTC, so in UTC its day ends an hour after it starts.
        #expect(FeedFold.upcoming(in: items, now: midnight.addingTimeInterval(-1), calendar: try calendar("UTC")).isEmpty)
    }
}

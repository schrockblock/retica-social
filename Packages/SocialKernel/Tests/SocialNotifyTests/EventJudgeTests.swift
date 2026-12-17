import Foundation
import Testing
import ReTiCA
@testable import SocialNotify

// MARK: - Scenario matrix (written before the tests)
//
// The promise: "A new event I can see, and a change or cancellation of one I am going to, banners
// me once with its title and the right day and time in my own time zone; nothing else about events
// does." Each packet goes the whole extension path (raw packet -> PushedPacket.decode -> judge),
// judged in America/New_York, en_GB unless a row says otherwise.
// S = 1797717600 = Sat 19 Dec 2026 22:00 UTC = "Sat 19 Dec at 17:00" in New York.
// Cast as in NotifyJudgeTests: Ada friend + Hill Street member, Bo member only, Cy stranger,
// Dee blocked (also friend and member). `going` lists E (hosted by Ada, "Potluck"), C (by Cy),
// D (by Dee).
//
// 1. A post with a valid event, every scope x sender x form of the ordinary-post matrix:
//    the ordinary post's decision with "posted" -> "posted an event" and body
//    "Potluck, Sat 19 Dec at 17:00" when inline; a nudge cannot tell: exactly the ordinary post's
//    nudge decision ("posted", ""). Silent cells stay silent (Cy, Dee, Bo outside the group).
// 2. Validity, Ada in Hill Street, inline, text "Bring a dish" (valid -> event banner,
//    invalid -> "Ada posted in Hill Street" "Bring a dish", as the fold drops the event and keeps
//    the text): title 1 / 80 valid, 0 / 81 invalid; untrimmed title; title with a line break or
//    BEL; title with ZWJ valid; place 1 / 120 valid, 121 / "" / untrimmed invalid; place absent or
//    absent valid; end = S invalid, S + 1 valid, end < S invalid; end S + 31 days valid, one second
//    more invalid; start or end after 9999-12-31 23:59:59 UTC invalid.
//    Unreadable, so SocialKernel drops the whole post and it is silent (RecordEnvelope.decode
//    re-checks the typed body): place or end an explicit null; an unknown key; start negative,
//    string, fraction; event not an object or null; title a number.
//    Empty or blank text + no photos + invalid event: silent (the fold drops the post).
//    Empty text + photos + invalid event: "Ada posted in Hill Street" "" (today's photo rule; the
//    judge does not check photos). Empty text, no photos, no event: unchanged, "... posted" "".
//    Empty text + valid event: the event banner.
// 3. Day and time: New York en_GB "Sat 19 Dec at 17:00"; Tokyo en_GB "Sun 20 Dec at 07:00" (another
//    day); UTC en_US "Sat, Dec 19 at 10:00 PM" (12-hour clock).
// 4. eventEdit:
//    | sender | post            | form   | event   | cancelled | expected                                |
//    | Ada    | E (Ada hosts)   | inline | place   | false     | "Ada changed Potluck at Six" "<day>, Elm St garden" |
//    | Ada    | E               | inline | no place| false     | "Ada changed ..." "<day>"               |
//    | Ada    | E               | inline | valid   | true      | "Ada cancelled Potluck" (snapshot title) "<day>" |
//    | Ada    | E               | nudge  | -       | either    | silent (no post to check, nothing to show) |
//    | Bo     | E (not his)     | inline | valid   | both      | silent (forged)                         |
//    | Ada    | not in going    | inline | valid   | both      | silent (I am not going)                 |
//    | Ada    | E, going nil    | inline | valid   | both      | silent                                  |
//    | Cy     | C (Cy hosts)    | inline | valid   | false     | "<cy8> changed ..." (the host is enough)|
//    | Dee    | D (Dee hosts)   | inline | valid   | both      | silent (blocked)                        |
//    | Ada    | E               | inline | invalid | both      | silent (the fold ignores it)            |
//    | Ada    | E               | inline | unreadable (null, unknown key) or an unknown key on the edit | silent |
//    | Ada    | E               | inline | cancelled missing / not a bool | silent           |
//    | Ada    | E as uppercase / short hex | inline | valid | false | silent                       |
//    Body cut: a 120-character place makes the body over 140: cut to 140 with an ellipsis.
// 5. rsvp (going, cantGo, none), from Ada on her event and from Bo on mine, inline and nudge:
//    silent.
// 6. Hidden words: title, place (new post, change); the old title (cancel): silent. A word
//    that is in neither: banner.
//
// Not modelled: the scope of an edit is not checked against the post's (the snapshot holds no
// scope; only the host can sign it). An event that ended after the snapshot was written still
// banners a change (the app rewrites the snapshot on its next change).

extension NotifyFixture {
    static let start: UInt64 = 1_797_717_600
    static let eventPost = Data(repeating: 0xE1, count: 32)
    static let cysEvent = Data(repeating: 0xC1, count: 32)
    static let deesEvent = Data(repeating: 0xD1, count: 32)

    struct Event: Codable {                                         // EventDetails
        var title: String
        var start: UInt64
        var end: UInt64? = nil
        var place: String? = nil
    }
    struct EventPost<E: Codable>: Codable { var text: String; var blobs: [Data] = []; var event: E }  // PostBody
    struct EventEdit<E: Codable>: Codable { var post: String; var event: E; var cancelled: Bool }    // EventEditBody
    struct RSVP: Codable { var post: String; var answer: String }                                    // RSVPBody

    static var goingSnapshot: NotifySnapshot {
        var snapshot = snapshot
        snapshot.going = [
            hex(eventPost): .init(host: ada.hash, title: "Potluck"),
            hex(cysEvent): .init(host: cy.hash, title: "Picnic"),
            hex(deesEvent): .init(host: dee.hash, title: "Party"),
        ]
        return snapshot
    }

    static func judgeEvent(_ raw: Data, snapshot: NotifySnapshot? = goingSnapshot, zone: String = "America/New_York",
                           locale: String = "en_GB") -> NotifyDecision {
        PushedPacket.decode(raw: raw, identity: me, snapshot: snapshot)
            .map { NotifyJudge.decide($0, snapshot: snapshot, timeZone: TimeZone(identifier: zone)!,
                                      locale: Locale(identifier: locale)) } ?? .silent
    }

    /// The judge handed a signed record directly, for records too big to travel inline in one
    /// packet (they go as nudges, which carry no event): the rules still hold for them.
    static func judgeRecord<Body: Codable>(_ body: Body, kind: String, scope: String, by sender: Identity,
                                           snapshot: NotifySnapshot = goingSnapshot) throws -> NotifyDecision {
        NotifyJudge.decide(.inline(recordJSON: try record(body, kind: kind, scope: scope, by: sender)),
                           snapshot: snapshot, timeZone: TimeZone(identifier: "America/New_York")!,
                           locale: Locale(identifier: "en_GB"))
    }
}

@Suite struct EventJudgeTests {
    typealias F = NotifyFixture
    static let day = "Sat 19 Dec at 17:00"
    static let potluck = F.Event(title: "Potluck", start: F.start, place: "Elm St garden")

    // MARK: 1. A new event, every audience

    @Test(arguments: Cell.all.filter { [.friendsCirclePost, .publicLogPost, .groupPost].contains($0.variant) })
    func newEventFollowsThePostRules(_ cell: Cell) throws {
        let sender = cell.who.identity
        let scope: String = switch cell.variant {
        case .friendsCirclePost: F.circle(F.friendsCircle(of: sender.hash))
        case .publicLogPost: F.publicLog(sender)
        default: F.circle(F.group)
        }
        let raw = try F.pushed(F.EventPost(text: "Bring a dish", event: Self.potluck), kind: "post", scope: scope,
                               by: sender, nudge: cell.nudge)
        let decision = F.judgeEvent(raw)
        guard let expected = cell.expected else {
            #expect(decision == .silent)
            return
        }
        if cell.nudge {
            #expect(decision == .banner(title: expected.title, body: ""))
        } else {
            let title = expected.title.replacingOccurrences(of: " posted", with: " posted an event")
            #expect(decision == .banner(title: title, body: "Potluck, \(Self.day)"))
        }
    }

    // MARK: 2. Validity

    struct Sample: Sendable, CustomTestStringConvertible {
        var name: String
        var valid: Bool
        var event: PacketJSONValue
        /// SocialKernel cannot read the post at all (`RecordEnvelope.decode` re-checks the typed
        /// body): the fold drops it whole, so it is silent.
        var unreadable = false
        var testDescription: String { name }
    }

    static func event(title: PacketJSONValue = .string("Potluck"), start: PacketJSONValue = .uint(F.start),
                      end: PacketJSONValue? = nil, place: PacketJSONValue? = nil) -> PacketJSONValue {
        var fields: [String: PacketJSONValue] = ["title": title, "start": start]
        if let end { fields["end"] = end }
        if let place { fields["place"] = place }
        return .object(fields)
    }

    static let samples: [Sample] = [
        Sample(name: "title 1", valid: true, event: event(title: .string("P"))),
        Sample(name: "title 80", valid: true, event: event(title: .string(String(repeating: "t", count: 80)))),
        Sample(name: "title 0", valid: false, event: event(title: .string(""))),
        Sample(name: "title 81", valid: false, event: event(title: .string(String(repeating: "t", count: 81)))),
        Sample(name: "title untrimmed", valid: false, event: event(title: .string(" Potluck"))),
        Sample(name: "title line break", valid: false, event: event(title: .string("Pot\nluck"))),
        Sample(name: "title BEL", valid: false, event: event(title: .string("Pot\u{7}luck"))),
        Sample(name: "title ZWJ", valid: true, event: event(title: .string("Pot\u{200D}luck"))),
        Sample(name: "title a number", valid: false, event: event(title: .uint(7)), unreadable: true),
        Sample(name: "place 1", valid: true, event: event(place: .string("x"))),
        Sample(name: "place 120", valid: true, event: event(place: .string(String(repeating: "p", count: 120)))),
        Sample(name: "place 121", valid: false, event: event(place: .string(String(repeating: "p", count: 121)))),
        Sample(name: "place empty", valid: false, event: event(place: .string(""))),
        Sample(name: "place untrimmed", valid: false, event: event(place: .string("Elm St "))),
        Sample(name: "place null", valid: false, event: event(place: .null), unreadable: true),
        Sample(name: "end at start", valid: false, event: event(end: .uint(F.start))),
        Sample(name: "end after start", valid: true, event: event(end: .uint(F.start + 1))),
        Sample(name: "end before start", valid: false, event: event(end: .uint(F.start - 1))),
        Sample(name: "end null", valid: false, event: event(end: .null), unreadable: true),
        Sample(name: "end 31 days on", valid: true, event: event(end: .uint(F.start + 31 * 86_400))),
        Sample(name: "end 31 days and a second on", valid: false, event: event(end: .uint(F.start + 31 * 86_400 + 1))),
        Sample(name: "start after 9999", valid: false, event: event(start: .uint(253_402_300_800))),
        Sample(name: "end after 9999", valid: false,
               event: event(start: .uint(253_402_300_799), end: .uint(253_402_300_800))),
        Sample(name: "start negative", valid: false, event: event(start: .int(-1)), unreadable: true),
        Sample(name: "start a string", valid: false, event: event(start: .string("\(F.start)")), unreadable: true),
        Sample(name: "start a fraction", valid: false, event: event(start: .double(1.5)), unreadable: true),
        Sample(name: "an unknown key", valid: false, event: .object(["title": .string("Potluck"), "start": .uint(F.start),
                                                                    "extra": .bool(true)]), unreadable: true),
        Sample(name: "not an object", valid: false, event: .string("Potluck"), unreadable: true),
        Sample(name: "null", valid: false, event: .null, unreadable: true),
    ]

    @Test(arguments: samples)
    func anInvalidEventJudgesAsAnOrdinaryPost(_ sample: Sample) throws {
        // Handed the record directly: a 120-character place does not fit in one inline packet.
        let decision = try F.judgeRecord(F.EventPost(text: "Bring a dish", event: sample.event), kind: "post",
                                         scope: F.circle(F.group), by: F.ada)
        if sample.unreadable {
            #expect(decision == .silent)
        } else if sample.valid {
            guard case let .banner(title, body) = decision else {
                Issue.record("silent")
                return
            }
            #expect(title == "Ada posted an event in Hill Street")
            #expect(body.hasSuffix(", \(Self.day)"))
        } else {
            #expect(decision == .banner(title: "Ada posted in Hill Street", body: "Bring a dish"))
        }
    }

    /// The fold drops a post with no text, no photo and an invalid event, so no banner announces it.
    /// Blank text counts as none. A valid event with no text is the event.
    @Test func withNoTextOrPhotoAnInvalidEventIsSilentAndAValidOneIsTheEvent() throws {
        let bad = F.Event(title: "", start: F.start)
        for text in ["", "  \n "] {
            let invalid = try F.pushed(F.EventPost(text: text, event: bad), kind: "post",
                                       scope: F.circle(F.group), by: F.ada)
            #expect(F.judgeEvent(invalid) == .silent, "\(text.debugDescription)")
        }
        // An invalid event of the wrong type is no different.
        let wrongType = try F.pushed(F.EventPost(text: "", event: "Potluck"), kind: "post",
                                     scope: F.circle(F.group), by: F.ada)
        #expect(F.judgeEvent(wrongType) == .silent)
        let valid = try F.pushed(F.EventPost(text: "", event: Self.potluck), kind: "post",
                                 scope: F.circle(F.group), by: F.ada)
        #expect(F.judgeEvent(valid) == .banner(title: "Ada posted an event in Hill Street", body: "Potluck, \(Self.day)"))
    }

    /// With photos, the post keeps today's photo rule (the judge does not check photos): it
    /// banners as an ordinary post with no body, the invalid event left out. And a post with no
    /// text, no photos and no event at all keeps its old banner too.
    @Test func withAPhotoAnInvalidEventStillBannersAsAPost() throws {
        struct Photo: Codable { var blob: String }
        struct PhotoEventPost: Codable { var text: String; var blobs: [Data] = []; var media: [Photo]; var event: F.Event }
        let withPhoto = try F.pushed(PhotoEventPost(text: "", media: [Photo(blob: "ab")],
                                                    event: F.Event(title: "", start: F.start)),
                                     kind: "post", scope: F.circle(F.group), by: F.ada)
        #expect(F.judgeEvent(withPhoto) == .banner(title: "Ada posted in Hill Street", body: ""))
        let noEvent = try F.pushed(F.Post(text: ""), kind: "post", scope: F.circle(F.group), by: F.ada)
        #expect(F.judgeEvent(noEvent) == .banner(title: "Ada posted in Hill Street", body: ""))
    }

    // MARK: 3. Day and time in my own time zone and locale

    @Test(arguments: [
        ("America/New_York", "en_GB", "Sat 19 Dec at 17:00"),
        ("Asia/Tokyo", "en_GB", "Sun 20 Dec at 07:00"),
        ("UTC", "en_US", "Sat, Dec 19 at 10:00\u{202F}PM"),
    ])
    func dayAndTimeAreInMyTimeZone(_ zone: String, _ locale: String, _ expected: String) throws {
        let raw = try F.pushed(F.EventPost(text: "", event: Self.potluck), kind: "post",
                               scope: F.circle(F.group), by: F.ada)
        #expect(F.judgeEvent(raw, zone: zone, locale: locale)
                == .banner(title: "Ada posted an event in Hill Street", body: "Potluck, \(expected)"))
    }

    // MARK: 4. Changes and cancellations

    func edit<E: Codable>(_ event: E, cancelled: Bool, post: Data = F.eventPost, by sender: Identity = F.ada,
                          nudge: Bool = false) throws -> Data {
        try F.pushed(F.EventEdit(post: F.hex(post), event: event, cancelled: cancelled), kind: "eventEdit",
                     scope: F.circle(F.group), by: sender, nudge: nudge)
    }

    static let changed = F.Event(title: "Potluck at Six", start: F.start, place: "Elm St garden")

    @Test func theHostsChangeTellsMeTheNewTitleDayAndPlace() throws {
        #expect(F.judgeEvent(try edit(Self.changed, cancelled: false))
                == .banner(title: "Ada changed Potluck at Six", body: "\(Self.day), Elm St garden"))
        #expect(F.judgeEvent(try edit(F.Event(title: "Potluck", start: F.start), cancelled: false))
                == .banner(title: "Ada changed Potluck", body: Self.day))
        // Another day in another time zone.
        #expect(F.judgeEvent(try edit(Self.changed, cancelled: false), zone: "Asia/Tokyo")
                == .banner(title: "Ada changed Potluck at Six", body: "Sun 20 Dec at 07:00, Elm St garden"))
    }

    @Test func theHostsCancellationNamesTheEventIAmGoingTo() throws {
        #expect(F.judgeEvent(try edit(Self.changed, cancelled: true))
                == .banner(title: "Ada cancelled Potluck", body: Self.day))
    }

    @Test func aStrangerHostIsEnough() throws {
        #expect(F.judgeEvent(try edit(Self.changed, cancelled: false, post: F.cysEvent, by: F.cy))
                == .banner(title: "\(F.cy8) changed Potluck at Six", body: "\(Self.day), Elm St garden"))
    }

    @Test func aLongPlaceIsCut() throws {
        // Handed the record directly: it is too big for one inline packet.
        let place = String(repeating: "p", count: 120)
        let decision = try F.judgeRecord(
            F.EventEdit(post: F.hex(F.eventPost), event: F.Event(title: "Potluck", start: F.start, place: place),
                        cancelled: false),
            kind: "eventEdit", scope: F.circle(F.group), by: F.ada)
        guard case let .banner(_, body) = decision else {
            Issue.record("silent")
            return
        }
        #expect(body.count == NotifyJudge.bodyLimit)
        #expect(body.hasPrefix("\(Self.day), ppp"))
        #expect(body.hasSuffix("…"))
    }

    struct ExtraEdit: Codable { var post: String; var event: F.Event; var cancelled: Bool; var note: String }

    @Test(arguments: [false, true])
    func changesThatMustNotBannerAreSilent(_ cancelled: Bool) throws {
        var noGoing = F.goingSnapshot
        noGoing.going = nil
        let cases: [(String, Data, NotifySnapshot)] = [
            ("nudge", try edit(Self.changed, cancelled: cancelled, nudge: true), F.goingSnapshot),
            ("forged by Bo", try edit(Self.changed, cancelled: cancelled, by: F.bo), F.goingSnapshot),
            ("forged by Cy", try edit(Self.changed, cancelled: cancelled, by: F.cy), F.goingSnapshot),
            ("Ada on Cy's event", try edit(Self.changed, cancelled: cancelled, post: F.cysEvent), F.goingSnapshot),
            ("not going", try edit(Self.changed, cancelled: cancelled, post: F.myPost), F.goingSnapshot),
            ("no going list", try edit(Self.changed, cancelled: cancelled), noGoing),
            ("blocked host", try edit(Self.changed, cancelled: cancelled, post: F.deesEvent, by: F.dee), F.goingSnapshot),
            ("invalid event", try edit(F.Event(title: "Potluck", start: F.start, end: F.start), cancelled: cancelled),
             F.goingSnapshot),
            ("event not an object", try edit("Potluck", cancelled: cancelled), F.goingSnapshot),
            ("event with a null place", try edit(Self.event(place: .null), cancelled: cancelled), F.goingSnapshot),
            ("event with an unknown key",
             try edit(PacketJSONValue.object(["title": .string("Potluck"), "start": .uint(F.start), "x": .bool(true)]),
                      cancelled: cancelled), F.goingSnapshot),
            ("event lasting over 31 days",
             try edit(F.Event(title: "Potluck", start: F.start, end: F.start + 31 * 86_400 + 1), cancelled: cancelled),
             F.goingSnapshot),
            ("edit with an unknown key", try F.pushed(ExtraEdit(post: F.hex(F.eventPost), event: Self.changed,
                                                                cancelled: cancelled, note: "x"),
                                                      kind: "eventEdit", scope: F.circle(F.group), by: F.ada),
             F.goingSnapshot),
            ("uppercase post id", try F.pushed(F.EventEdit(post: F.hex(F.eventPost).uppercased(), event: Self.changed,
                                                           cancelled: cancelled),
                                               kind: "eventEdit", scope: F.circle(F.group), by: F.ada), F.goingSnapshot),
            ("short post id", try F.pushed(F.EventEdit(post: "e1e1", event: Self.changed, cancelled: cancelled),
                                           kind: "eventEdit", scope: F.circle(F.group), by: F.ada), F.goingSnapshot),
        ]
        for (name, raw, snapshot) in cases {
            #expect(F.judgeEvent(raw, snapshot: snapshot) == .silent, "\(name)")
        }
        // Each of the bad cases sits next to a good one: the same edit from Ada on her own event banners.
        #expect(F.judgeEvent(try edit(Self.changed, cancelled: cancelled)) != .silent)
    }

    @Test func aChangeWithoutAWellFormedCancelledFlagIsSilent() throws {
        struct NoFlag: Codable { var post: String; var event: F.Event }
        struct TextFlag: Codable { var post: String; var event: F.Event; var cancelled: String }
        let group = F.circle(F.group), post = F.hex(F.eventPost)
        #expect(F.judgeEvent(try F.pushed(NoFlag(post: post, event: Self.changed), kind: "eventEdit", scope: group,
                                     by: F.ada)) == .silent)
        #expect(F.judgeEvent(try F.pushed(TextFlag(post: post, event: Self.changed, cancelled: "true"), kind: "eventEdit",
                                     scope: group, by: F.ada)) == .silent)
    }

    // MARK: 5. Answers

    @Test(arguments: ["going", "cantGo", "none"])
    func answersAreSilent(_ answer: String) throws {
        for nudge in [false, true] {
            let onHers = try F.pushed(F.RSVP(post: F.hex(F.eventPost), answer: answer), kind: "rsvp",
                                      scope: F.circle(F.group), by: F.ada, nudge: nudge)
            let onMine = try F.pushed(F.RSVP(post: F.hex(F.myPost), answer: answer), kind: "rsvp",
                                      scope: F.circle(F.group), by: F.bo, nudge: nudge)
            #expect(F.judgeEvent(onHers) == .silent)
            #expect(F.judgeEvent(onMine) == .silent)
        }
    }

    // MARK: 6. Hidden words

    @Test func hiddenWordsInTheTitleOrPlaceSilenceEveryEventBanner() throws {
        func with(_ words: [String]) -> NotifySnapshot {
            var snapshot = F.goingSnapshot
            snapshot.hiddenWords = words
            return snapshot
        }
        let post = try F.pushed(F.EventPost(text: "Bring a dish", event: Self.potluck), kind: "post",
                                scope: F.circle(F.group), by: F.ada)
        let change = try edit(Self.changed, cancelled: false)
        let cancel = try edit(F.Event(title: "Gathering", start: F.start), cancelled: true)
        // A word in none of them: banners.
        for raw in [post, change, cancel] { #expect(F.judgeEvent(raw, snapshot: with(["zebra"])) != .silent) }
        #expect(F.judgeEvent(post, snapshot: with(["potluck"])) == .silent)        // title
        #expect(F.judgeEvent(post, snapshot: with(["garden"])) == .silent)         // place (not shown)
        #expect(F.judgeEvent(post, snapshot: with(["dish"])) == .silent)           // text (not shown)
        #expect(F.judgeEvent(change, snapshot: with(["six"])) == .silent)          // new title
        #expect(F.judgeEvent(change, snapshot: with(["garden"])) == .silent)       // new place
        #expect(F.judgeEvent(cancel, snapshot: with(["potluck"])) == .silent)      // the title shown
        #expect(F.judgeEvent(cancel, snapshot: with(["gathering"])) == .silent)    // the title sent
    }
}

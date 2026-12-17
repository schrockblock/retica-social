import Foundation

/// What makes a post an event: a title, when it starts, when it ends (optional) and where (optional).
/// Part of `PostBody` (left out when the post is not an event) and of `EventEditBody`.
/// Times are Unix seconds. JSON keys are the property names; a nil `end` or `place` is left out.
public struct EventDetails: Codable, Equatable, Sendable {
    public var title: String
    public var start: UInt64
    public var end: UInt64?      // after `start`
    public var place: String?

    public init(title: String, start: UInt64, end: UInt64? = nil, place: String? = nil) {
        self.title = title
        self.start = start
        self.end = end
        self.place = place
    }

    /// A title is 1 to 80 characters after trimming.
    public static let titleLimit = 1...80
    /// A place is 1 to 120 characters after trimming.
    public static let placeLimit = 1...120
    /// The latest a start or end may be: 9999-12-31 23:59:59 UTC, the last second every date
    /// formatter and calendar can show.
    public static let latestTime: UInt64 = 253_402_300_799
    /// The longest an event may last, `end` minus `start`: 31 days.
    public static let longestDuration: UInt64 = 31 * 86_400

    /// The same details trimmed, an empty place nil; or nil when they break a limit.
    /// Limits: title 1 to 80 characters and place 1 to 120 (Swift `Character`s, after trimming
    /// whitespace and newlines), neither with a control character (general category Cc, so a line
    /// break counts; Cf such as ZWJ does not); `start` and `end` at most `latestTime`; and `end`,
    /// when given, after `start` and at most `longestDuration` after it.
    public static func valid(title: String, start: UInt64, end: UInt64?, place: String?) -> EventDetails? {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard titleLimit.contains(title.count), !hasControl(title) else { return nil }
        var trimmedPlace: String?
        if let place {
            let trimmed = place.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                guard placeLimit.contains(trimmed.count), !hasControl(trimmed) else { return nil }
                trimmedPlace = trimmed
            }
        }
        guard start <= latestTime else { return nil }
        if let end {
            guard end > start, end <= latestTime, end - start <= longestDuration else { return nil }
        }
        return EventDetails(title: title, start: start, end: end, place: trimmedPlace)
    }

    /// Whether these details are exactly what `valid` gives for them: within the limits, and
    /// already trimmed with no empty place. What another phone sent is checked with this.
    public var isValid: Bool {
        Self.valid(title: title, start: start, end: end, place: place) == self
    }

    /// `end`, or with none the end of the day `start` falls on in `calendar` (the start of the
    /// next day there, so a day with a clock change is as long as it really is).
    public func over(in calendar: Calendar) -> Date {
        if let end { return Date(timeIntervalSince1970: TimeInterval(end)) }
        let day = calendar.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(start)))
        return calendar.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86_400)
    }

    /// Only general category Cc counts as control (never Cf, so ZWJ and ZWNJ pass).
    private static func hasControl(_ s: String) -> Bool {
        s.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }
}

/// Body of an `rsvp` record, in its post's scope: my answer to an event. The latest per person
/// counts; `none` takes an answer back.
public struct RSVPBody: Codable, Equatable, Sendable {      // kind .rsvp
    public enum Answer: String, Codable, Sendable { case going, cantGo, none }
    public var post: RecordID
    public var answer: Answer

    public init(post: RecordID, answer: Answer) {
        self.post = post
        self.answer = answer
    }
}

/// Body of an `eventEdit` record, in its post's scope: the host replaces the event's details
/// whole, or cancels it. Counts only from the post's own author; cancelling is final.
public struct EventEditBody: Codable, Equatable, Sendable { // kind .eventEdit
    public var post: RecordID
    public var event: EventDetails
    public var cancelled: Bool

    public init(post: RecordID, event: EventDetails, cancelled: Bool) {
        self.post = post
        self.event = event
        self.cancelled = cancelled
    }
}

/// An event as the feed shows it (`FeedItem.event`).
public struct FeedEvent: Equatable, Sendable {              // FeedItem.event: FeedEvent?
    public var details: EventDetails
    public var cancelled: Bool
    public var going: [IdentityHash]     // by when they answered, then id
    public var cantGo: [IdentityHash]
    public var myAnswer: RSVPBody.Answer // .none when I have not answered
    /// The time or place changed after my own "going". Never for the host.
    public var changedSinceMyAnswer: Bool

    public init(
        details: EventDetails, cancelled: Bool = false, going: [IdentityHash] = [],
        cantGo: [IdentityHash] = [], myAnswer: RSVPBody.Answer = .none, changedSinceMyAnswer: Bool = false
    ) {
        self.details = details
        self.cancelled = cancelled
        self.going = going
        self.cantGo = cantGo
        self.myAnswer = myAnswer
        self.changedSinceMyAnswer = changedSinceMyAnswer
    }
}

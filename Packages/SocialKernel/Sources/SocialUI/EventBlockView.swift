import SwiftUI
import SocialKernel
import SocialFeatures

/// The words an event shows, in the reader's own time zone and locale. Pure, so the card, the
/// "Coming up" row and the list all say the same thing.
enum EventText {
    /// "Sat 19 Dec, 5:00 PM – 8:00 PM" (the order of day and month is the locale's). An end on
    /// another day gets its own day: "Sat 19 Dec, 10:00 PM – Sun 20 Dec, 2:00 AM". No end: the
    /// start alone.
    static func dateRange(_ details: EventDetails, calendar: Calendar = .current,
                          locale: Locale = .current) -> String {
        let start = date(details.start)
        let startText = "\(day(start, calendar: calendar, locale: locale)), \(time(start, calendar: calendar, locale: locale))"
        guard let endSeconds = details.end else { return startText }
        let end = date(endSeconds)
        if calendar.isDate(start, inSameDayAs: end) {
            return "\(startText) – \(time(end, calendar: calendar, locale: locale))"
        }
        return "\(startText) – \(day(end, calendar: calendar, locale: locale)), \(time(end, calendar: calendar, locale: locale))"
    }

    /// "12 going"; with nobody going but someone who can't, "1 can't go"; nil when no one answered.
    static func countLine(_ event: FeedEvent) -> String? {
        if !event.going.isEmpty { return "\(event.going.count) going" }
        if !event.cantGo.isEmpty { return "\(event.cantGo.count) can't go" }
        return nil
    }

    /// When, for the "Coming up" row: "on now" once it has started, "Today 5 PM", "Tomorrow 5 PM",
    /// "Saturday 5 PM" within the week, then "Sat 26 Dec, 5 PM".
    static func soon(_ details: EventDetails, now: Date, calendar: Calendar = .current,
                     locale: Locale = .current) -> String {
        let start = date(details.start)
        if start <= now { return "on now" }
        let hour = shortTime(start, calendar: calendar, locale: locale)
        if calendar.isDate(start, inSameDayAs: now) { return "Today \(hour)" }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
           calendar.isDate(start, inSameDayAs: tomorrow) { return "Tomorrow \(hour)" }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now),
                                           to: calendar.startOfDay(for: start)).day ?? 0
        if days < 7 {
            return "\(start.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).weekday(.wide))) \(hour)"
        }
        return "\(day(start, calendar: calendar, locale: locale)), \(hour)"
    }

    /// "Coming up: Potluck, Saturday 5 PM"
    static func comingUpLine(_ details: EventDetails, now: Date, calendar: Calendar = .current,
                             locale: Locale = .current) -> String {
        "Coming up: \(details.title), \(soon(details, now: now, calendar: calendar, locale: locale))"
    }

    /// Whether the event is over at `now`: `EventDetails.over(in:)`, as the reducers judge it.
    static func isOver(_ details: EventDetails, now: Date, calendar: Calendar = .current) -> Bool {
        now >= details.over(in: calendar)
    }

    static func date(_ seconds: UInt64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    private static func style(_ calendar: Calendar, _ locale: Locale) -> Date.FormatStyle {
        Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
    }

    /// "Sat 19 Dec"
    private static func day(_ date: Date, calendar: Calendar, locale: Locale) -> String {
        date.formatted(style(calendar, locale).weekday(.abbreviated).day().month(.abbreviated))
    }

    /// "5:00 PM"
    private static func time(_ date: Date, calendar: Calendar, locale: Locale) -> String {
        date.formatted(style(calendar, locale).hour().minute())
    }

    /// "5 PM", or "5:30 PM" when the minutes matter.
    private static func shortTime(_ date: Date, calendar: Calendar, locale: Locale) -> String {
        calendar.component(.minute, from: date) == 0
            ? date.formatted(style(calendar, locale).hour())
            : time(date, calendar: calendar, locale: locale)
    }
}

/// The block an event puts above a post's text:
///
///     Sat 19 Dec, 5:00 PM – 8:00 PM
///     Potluck
///     Elm St garden
///     12 going
///     [ I'm going ]   [ Can't go ]
///
/// The count line opens the names ("Going", then "Can't go"). The answer I gave is highlighted;
/// tapping it takes it back. Once over, no buttons and "Ended"; cancelled, "Cancelled" and no
/// buttons. A `TimelineView` re-checks every minute, so an event ends on screen without a relaunch.
struct EventBlockView: View {
    let event: FeedEvent
    let people: People?
    /// "I'm going" / "Can't go". nil: no buttons (a profile timeline).
    let onAnswer: ((RSVPBody.Answer) -> Void)?
    @State private var showsNames = false

    var body: some View {
        TimelineView(.everyMinute) { _ in
            // `Date.now` rather than the entry's date: the entry is the start of the minute, and an
            // end can fall inside one.
            let over = EventText.isOver(event.details, now: .now)
            content(over: over)
        }
        .sheet(isPresented: $showsNames) {
            NavigationStack {
                EventAnswersView(event: event, people: people ?? People())
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showsNames = false }
                                .accessibilityIdentifier("event.names.done")
                        }
                    }
            }
            .presentationDetents([.medium, .large])
        }
    }

    private func content(over: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "calendar")
                    .foregroundStyle(FeedStyle.accent)
                Text(EventText.dateRange(event.details))
                    .strikethrough(event.cancelled)
                    .accessibilityIdentifier("event.when")
            }
            .font(.subheadline.weight(.semibold))
            Text(event.details.title)
                .font(.headline)
                .strikethrough(event.cancelled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("event.title")
            if let place = event.details.place {
                Label(place, systemImage: "mappin.and.ellipse")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("event.place")
            }
            if let count = EventText.countLine(event), people == nil {
                Text(count)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("event.count")
            } else if let count = EventText.countLine(event) {
                Button {
                    showsNames = true
                } label: {
                    Text(count)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(FeedStyle.accent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Shows who is going")
                .accessibilityIdentifier("event.count")
            }
            if event.cancelled {
                status("Cancelled", id: "event.cancelled", color: .red)
            } else if over {
                status("Ended", id: "event.ended", color: .secondary)
            } else if let onAnswer {
                HStack(spacing: 8) {
                    answerButton(EventAnswering.goingLabel, symbol: "checkmark.circle",
                                 chosenSymbol: "checkmark.circle.fill",
                                 answer: .going, id: "event.going", action: onAnswer)
                    answerButton(EventAnswering.cantGoLabel, symbol: "xmark.circle",
                                 chosenSymbol: "xmark.circle.fill",
                                 answer: .cantGo, id: "event.cantGo", action: onAnswer)
                }
                .padding(.top, 4)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(FeedStyle.accent.opacity(0.06), in: .rect(cornerRadius: FeedStyle.cardCorner))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("event.block")
    }

    private func status(_ text: String, id: String, color: Color) -> some View {
        Text(text)
            .font(.subheadline.weight(.bold))
            .foregroundStyle(color)
            .padding(.top, 2)
            .accessibilityIdentifier(id)
    }

    private func answerButton(_ title: String, symbol: String, chosenSymbol: String, answer: RSVPBody.Answer,
                              id: String, action: @escaping (RSVPBody.Answer) -> Void) -> some View {
        let chosen = event.myAnswer == answer
        return Button {
            action(answer)
        } label: {
            Label(title, systemImage: chosen ? chosenSymbol : symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(chosen ? Color.white : FeedStyle.accent)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                .background(chosen ? FeedStyle.accent : FeedStyle.accent.opacity(0.1),
                            in: .rect(cornerRadius: FeedStyle.cardCorner))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .accessibilityIdentifier(id)
    }
}

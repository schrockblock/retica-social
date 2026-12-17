import SwiftUI
import SocialKernel
import SocialFeatures

/// An event's fields: title, start, an optional end and an optional place. Used inside the
/// composer box (as a stack) and in the host's "Edit event" sheet (as `Form` rows), so it is only
/// the fields, with no container of its own.
struct EventFormFields: View {
    @Binding var draft: EventDraft

    var body: some View {
        TextField("Title", text: $draft.title)
            .accessibilityIdentifier("event.form.title")
        DatePicker("Starts", selection: Binding(get: { draft.start }, set: { draft = Self.moving(draft, to: $0) }))
            .accessibilityIdentifier("event.form.start")
        Toggle("End time", isOn: Binding(
            get: { draft.end != nil },
            set: { on in draft.end = on ? draft.start.addingTimeInterval(3_600) : nil }))
            .tint(FeedStyle.accent)
            .accessibilityIdentifier("event.form.hasEnd")
        if let end = draft.end {
            DatePicker("Ends", selection: Binding(get: { end }, set: { draft.end = $0 }),
                       in: draft.start...)
                .accessibilityIdentifier("event.form.end")
        }
        TextField("Place (optional)", text: $draft.place)
            .accessibilityIdentifier("event.form.place")
        if let hint = EventFormFields.hint(draft) {
            Text(hint)
                .font(.caption)
                .foregroundStyle(.red)
                .accessibilityIdentifier("event.form.hint")
        }
    }

    /// A new start. The end moves by the same amount, as in Calendar, so the event keeps its length
    /// and the Ends picker never holds a time before its range. (Moving it only once the start
    /// passed it went wrong with the keypad, whose in-between times, such as 12:06 on the way to
    /// 6:30, stretched the length first.)
    static func moving(_ draft: EventDraft, to start: Date) -> EventDraft {
        var moved = draft
        moved.start = start
        if let end = draft.end {
            moved.end = end.addingTimeInterval(start.timeIntervalSince(draft.start))
        }
        return moved
    }

    /// Why the draft cannot be sent yet, once there is something to say: a title or place over its
    /// limit, a line break or other control character, an end not after the start or more than 31
    /// days after it, or a date after the year 9999. nil while the
    /// title is just empty (Post or Save is simply off).
    static func hint(_ draft: EventDraft) -> String? {
        guard draft.details == nil else { return nil }
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let place = draft.place.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.count > EventDetails.titleLimit.upperBound {
            return "The title can be up to \(EventDetails.titleLimit.upperBound) characters."
        }
        if place.count > EventDetails.placeLimit.upperBound {
            return "The place can be up to \(EventDetails.placeLimit.upperBound) characters."
        }
        if let end = draft.end, EventDraft.seconds(end) <= EventDraft.seconds(draft.start) {
            return "The end must be after the start."
        }
        if let end = draft.end,
           EventDraft.seconds(end) - EventDraft.seconds(draft.start) > EventDetails.longestDuration {
            return "An event can last up to 31 days."
        }
        if max(EventDraft.seconds(draft.start), draft.end.map(EventDraft.seconds) ?? 0) > EventDetails.latestTime {
            return "Pick a date before the year 10000."
        }
        if hasControl(title) || hasControl(place) {
            return "The title and place must be on one line."
        }
        if title.isEmpty { return nil }
        return "This event can't be posted as it is."
    }

    /// A line break, tab or other control character (general category Cc), as `EventDetails.valid`
    /// refuses them.
    private static func hasControl(_ s: String) -> Bool {
        s.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }
}

/// The event part of the composer box: the fields, and a button that takes the event off again.
struct ComposerEventForm: View {
    @Binding var draft: EventDraft
    let disabled: Bool
    let onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Event", systemImage: "calendar")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(FeedStyle.accent)
                Spacer()
                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 36, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(disabled)
                .accessibilityLabel("Remove event")
                .accessibilityIdentifier("composer.event.remove")
            }
            EventFormFields(draft: $draft)
                .textFieldStyle(.roundedBorder)
                .font(.subheadline)
        }
        .padding(10)
        .background(FeedStyle.accent.opacity(0.06), in: .rect(cornerRadius: FeedStyle.cardCorner))
        .disabled(disabled)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("composer.event")
    }
}

/// The host's "Edit event" sheet: title, time and place (not the text or photos), with Cancel and
/// Save. Save asks before anything is sent (the reducer's "Change this event?").
struct EventEditSheet: View {
    @Binding var draft: EventDraft
    let canSave: Bool
    let error: String?
    let onSave: () -> Void
    let onCancel: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    EventFormFields(draft: $draft)
                } footer: {
                    Text("Everyone going will be told. A copy someone added to their calendar won't change.")
                }
                if let error {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .navigationTitle("Edit Event")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", action: onCancel)
                        .accessibilityIdentifier("event.edit.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: onSave)
                        .disabled(!canSave)
                        .accessibilityIdentifier("event.edit.save")
                }
            }
        }
        .accessibilityIdentifier("event.edit")
    }
}

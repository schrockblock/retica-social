import SwiftUI
import SocialKernel

#if os(iOS) && canImport(EventKitUI)
import EventKit
import EventKitUI

/// "Add to Calendar": the phone's own new-event sheet (`EKEventEditViewController`), filled in with
/// the event's title, start, end, place (as the location) and the post's text (as notes).
///
/// It asks for no calendar permission: since iOS 17 this sheet runs out of process, and the person
/// saves the event themselves; the app never reads or writes the calendar. The event saved is a
/// copy, so a later change to the event does not reach it.
///
/// With no end time the copy lasts an hour (the calendar needs an end; the app's own "over" is the
/// end of the day, which would make a day-long block).
struct AddToCalendarSheet: UIViewControllerRepresentable {
    let details: EventDetails
    let notes: String
    let onDone: () -> Void

    /// One store for the sheet's whole life: making one asks for nothing.
    @MainActor private static let store = EKEventStore()

    static func event(_ details: EventDetails, notes: String, in store: EKEventStore) -> EKEvent {
        let event = EKEvent(eventStore: store)
        event.title = details.title
        let start = Date(timeIntervalSince1970: TimeInterval(details.start))
        event.startDate = start
        event.endDate = details.end.map { Date(timeIntervalSince1970: TimeInterval($0)) }
            ?? start.addingTimeInterval(3_600)
        event.location = details.place
        let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        event.notes = trimmed.isEmpty ? nil : trimmed
        return event
    }

    func makeCoordinator() -> Coordinator { Coordinator(onDone: onDone) }

    func makeUIViewController(context: Context) -> EKEventEditViewController {
        let controller = EKEventEditViewController()
        controller.eventStore = Self.store
        controller.event = Self.event(details, notes: notes, in: Self.store)
        controller.editViewDelegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: EKEventEditViewController, context: Context) {
        context.coordinator.onDone = onDone
    }

    final class Coordinator: NSObject, EKEventEditViewDelegate {
        var onDone: () -> Void

        init(onDone: @escaping () -> Void) { self.onDone = onDone }

        func eventEditViewController(_ controller: EKEventEditViewController,
                                     didCompleteWith action: EKEventEditViewAction) {
            onDone()
        }
    }
}
#endif

/// The post page's "Add to Calendar" button and its sheet. iPhone and iPad only; elsewhere nothing.
struct AddToCalendarButton: View {
    let details: EventDetails
    let notes: String
    @State private var isOpen = false

    var body: some View {
        #if os(iOS) && canImport(EventKitUI)
        Button {
            isOpen = true
        } label: {
            Label("Add to Calendar", systemImage: "calendar.badge.plus")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(FeedStyle.accent)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 4)
        .accessibilityIdentifier("event.addToCalendar")
        .sheet(isPresented: $isOpen) {
            AddToCalendarSheet(details: details, notes: notes) { isOpen = false }
                .ignoresSafeArea()
        }
        #else
        EmptyView()
        #endif
    }
}

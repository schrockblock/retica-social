import SwiftUI
import SocialKernel
import SocialFeatures

/// Who answered an event, by name: "Going", then "Can't go", each in the order they answered.
/// Opened from the card's count line ("12 going").
struct EventAnswersView: View {
    let event: FeedEvent
    let people: People

    var body: some View {
        List {
            section("Going", people: event.going, id: "event.names.going")
            section(EventAnswering.cantGoLabel, people: event.cantGo, id: "event.names.cantGo")
        }
        .navigationTitle(event.details.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .accessibilityIdentifier("event.names")
    }

    @ViewBuilder
    private func section(_ title: String, people list: [IdentityHash], id: String) -> some View {
        Section {
            if list.isEmpty {
                Text("No one")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(list, id: \.self) { person in
                    HStack(spacing: 10) {
                        InitialsAvatar(name: people.name(of: person), person: person, size: 32)
                        Text(people.name(of: person))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("event.names.person")
                }
            }
        } header: {
            Text("\(title) (\(list.count))")
        }
        .accessibilityIdentifier(id)
    }
}

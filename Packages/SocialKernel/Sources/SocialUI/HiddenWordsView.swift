import SwiftUI
import ComposableArchitecture
import SocialFeatures

/// Me tab > Hidden words: add a word or phrase, and the list, newest first, each with Remove.
struct HiddenWordsView: View {
    @Bindable var store: StoreOf<HiddenWordsFeature>

    var body: some View {
        Form {
            Section {
                HStack {
                    TextField("Add a word or phrase", text: $store.newWord)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .submitLabel(.done)
                        .onSubmit { store.send(.addTapped) }
                        .accessibilityIdentifier("hiddenWords.new")
                    Button("Add") { store.send(.addTapped) }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("hiddenWords.add")
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if let error = store.error {
                        Text(error)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("hiddenWords.error")
                    }
                    Text("You won't see other people's posts, comments or group invitations containing these words. Only you can see this list, and removing a word brings everything back. Words inside photos aren't detected.")
                }
            }

            if !store.words.isEmpty {
                Section("Hidden words") {
                    ForEach(store.words.entries, id: \.self) { entry in
                        HStack {
                            Text(entry)
                            Spacer()
                            Button("Remove") { store.send(.removeTapped(entry)) }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Remove \(entry)")
                        }
                        .accessibilityIdentifier("hiddenWords.row")
                    }
                }
            }
        }
        .navigationTitle("Hidden words")
    }
}

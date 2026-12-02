import SwiftUI
import ComposableArchitecture
import SocialFeatures

public struct OnboardingView: View {
    @Bindable var store: StoreOf<OnboardingFeature>

    public init(store: StoreOf<OnboardingFeature>) {
        self.store = store
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Your name", text: $store.name)
                        .textContentType(.name)
                        .accessibilityIdentifier("onboarding.name")
                        .onSubmit { store.send(.submitTapped) }
                } header: {
                    Text("What should people call you?")
                } footer: {
                    if let error = store.error {
                        Text(error).foregroundStyle(.red)
                    } else {
                        Text("Your friends see this name next to your posts.")
                    }
                }
                Section {
                    Button {
                        store.send(.submitTapped)
                    } label: {
                        Text("Continue")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .disabled(store.isSaving)
                    .accessibilityIdentifier("onboarding.continue")
                }
            }
            .navigationTitle("Welcome")
        }
    }
}

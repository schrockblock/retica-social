import SwiftUI
import ComposableArchitecture
import SocialKernel
import SocialFeatures

/// Settings > Relays: the relays the mesh dials, each with an on/off switch; swipe to remove; a
/// form to add one.
public struct RelaySettingsView: View {
    @Bindable var store: StoreOf<RelaySettingsFeature>

    public init(store: StoreOf<RelaySettingsFeature>) {
        self.store = store
    }

    public var body: some View {
        Form {
            Section {
                if store.relays.isEmpty {
                    Text("No relays. You can still reach people nearby, but not over the internet.")
                        .foregroundStyle(.secondary)
                }
                ForEach(store.relays) { relay in
                    Toggle(isOn: Binding(
                        get: { relay.enabled },
                        set: { _ in store.send(.toggleEnabled(id: relay.id)) }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(relay.host)
                            Text("Port \(String(relay.port))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("relays.row.\(relay.id)")
                }
                .onDelete { store.send(.removeAtOffsets($0)) }
            } header: {
                Text("Relays")
            } footer: {
                Text("Your phone connects to every relay that is switched on. Swipe left to remove one.")
            }

            Section {
                TextField("Host", text: $store.newHost)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                    .accessibilityIdentifier("relays.newHost")
                TextField("Port", text: $store.newPort)
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif
                    .accessibilityIdentifier("relays.newPort")
                Button {
                    store.send(.addTapped)
                } label: {
                    Text("Add Relay")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("relays.add")
            } header: {
                Text("Add a relay")
            } footer: {
                if let error = store.error {
                    Text(error).foregroundStyle(.red)
                }
            }

            Section {
                Button {
                    store.send(.resetToDefaultTapped)
                } label: {
                    Text("Use Only the Default Relay")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("relays.reset")
            }
        }
        .navigationTitle("Relays")
    }
}

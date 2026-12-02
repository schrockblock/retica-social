import SwiftUI
import ComposableArchitecture
import SocialFeatures
import SocialKernel

/// The Me tab: my profile (Edit, my friends, my posts) with the connection status, my code and the
/// relay settings under the Edit button.
struct MeView: View {
    @Bindable var store: StoreOf<AppFeature>

    var body: some View {
        NavigationStack {
            ProfileView(store: store.scope(state: \.meProfile, action: \.meProfile)) {
                Section {
                    HStack {
                        Label("Status", systemImage: store.isOnline ? "antenna.radiowaves.left.and.right" : "wifi.slash")
                        Spacer()
                        Text(store.isOnline ? "Connected" : "Offline")
                            .foregroundStyle(store.isOnline ? .green : .secondary)
                            .accessibilityIdentifier("me.status")
                    }
                    NavigationLink {
                        myCode
                    } label: {
                        Label("My code", systemImage: "qrcode")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("me.myCode")
                    NavigationLink {
                        RelaySettingsView(store: store.scope(state: \.relays, action: \.relays))
                    } label: {
                        HStack {
                            Label("Relays", systemImage: "point.3.connected.trianglepath.dotted")
                            Spacer()
                            Text(relaySummary)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("me.relays")
                }
            }
        }
    }

    private var relaySummary: String {
        let enabled = store.relays.relays.filter(\.enabled)
        switch enabled.count {
        case 0: return "None"
        case 1: return enabled[0].host
        default: return "\(enabled.count) on"
        }
    }

    @ViewBuilder
    private var myCode: some View {
        if let contact = store.friends.myContact {
            MyCodeView(contact: contact, name: store.displayName)
        } else {
            ContentUnavailableView(
                "No code", systemImage: "qrcode",
                description: Text("Your ID's key isn't available."))
                .navigationTitle("My code")
        }
    }
}

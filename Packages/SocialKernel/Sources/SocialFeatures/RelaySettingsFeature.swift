import Foundation
import ComposableArchitecture
import SocialKernel

extension SharedKey where Self == AppStorageKey<[MeshRelay]>.Default {
    /// The relays the mesh dials, stored in UserDefaults as JSON. A fresh install has Gaefu,
    /// enabled (auto-connect on).
    public static var relays: Self {
        Self[.appStorage("reticasocialRelays"), default: MeshRelay.defaultList]
    }
}

/// Settings > Relays: list, add, remove, and enable or disable the relays the mesh dials. Adapted
/// from Nbhd's `RelaySettings` (validation, no duplicates), persisted with `@Shared(.relays)`.
@Reducer
public struct RelaySettingsFeature {
    @ObservableState
    public struct State: Equatable {
        @Shared(.relays) public var relays: [MeshRelay]
        public var newHost: String
        public var newPort: String
        public var error: String?

        public init(newHost: String = "", newPort: String = RelaySettingsFeature.defaultPortText, error: String? = nil) {
            self.newHost = newHost
            self.newPort = newPort
            self.error = error
        }
    }

    public enum Action: BindableAction {
        case binding(BindingAction<State>)
        case addTapped
        case removeTapped(id: MeshRelay.ID)
        case removeAtOffsets(IndexSet)
        case toggleEnabled(id: MeshRelay.ID)
        case resetToDefaultTapped
    }

    public static let defaultPortText = "4242"
    public static let invalidRelayMessage = "Enter a host name and a port from 1 to 65535."
    public static let duplicateRelayMessage = "That relay is already in the list."

    public init() {}

    public var body: some ReducerOf<Self> {
        BindingReducer()
        Reduce { state, action in
            switch action {
            case .binding:
                state.error = nil
                return .none

            case .addTapped:
                guard let relay = MeshRelay.parse(host: state.newHost, port: state.newPort) else {
                    state.error = Self.invalidRelayMessage
                    return .none
                }
                guard !state.relays.contains(where: { $0.id == relay.id }) else {
                    state.error = Self.duplicateRelayMessage
                    return .none
                }
                state.$relays.withLock { $0.append(relay) }
                state.newHost = ""
                state.newPort = Self.defaultPortText
                state.error = nil
                return .none

            case let .removeTapped(id):
                state.$relays.withLock { $0.removeAll { $0.id == id } }
                return .none

            case let .removeAtOffsets(offsets):
                state.$relays.withLock { $0.remove(atOffsets: offsets) }
                return .none

            case let .toggleEnabled(id):
                state.$relays.withLock { relays in
                    guard let index = relays.firstIndex(where: { $0.id == id }) else { return }
                    relays[index].enabled.toggle()
                }
                return .none

            case .resetToDefaultTapped:
                state.$relays.withLock { $0 = MeshRelay.defaultList }
                state.error = nil
                return .none
            }
        }
    }
}

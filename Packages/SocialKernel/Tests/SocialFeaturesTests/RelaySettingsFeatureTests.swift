import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
@testable import SocialFeatures

@MainActor
@Suite struct RelaySettingsFeatureTests {
    let other = MeshRelay(host: "relay.example.org", port: 4965)

    func makeStore(_ state: RelaySettingsFeature.State = RelaySettingsFeature.State()) -> TestStoreOf<RelaySettingsFeature> {
        TestStore(initialState: state) { RelaySettingsFeature() }
    }

    @Test func aFreshInstallDialsGaefuOnly() {
        let state = RelaySettingsFeature.State()
        #expect(state.relays == [MeshRelay(host: "gaefu.ddns.net", port: 4242, enabled: true)])
        #expect(MeshRelay.gaefu.enabled, "auto-connect is on by default")
    }

    @Test func addingAValidRelayAppendsItPersistsItAndClearsTheForm() async {
        let store = makeStore()
        await store.send(.binding(.set(\.newHost, "  relay.example.org "))) { $0.newHost = "  relay.example.org " }
        await store.send(.binding(.set(\.newPort, "4965"))) { $0.newPort = "4965" }
        await store.send(.addTapped) {
            $0.$relays.withLock { $0 = [.gaefu, other] }
            $0.newHost = ""
            $0.newPort = "4242"
        }
        // Another reader of the same storage (the app runtime) sees it.
        @Shared(.relays) var stored
        #expect(stored == [.gaefu, other])
    }

    /// One test, not parameterized: the cases of a parameterized test share one `@Shared` storage
    /// (dependencies are scoped per test, not per case), so a case that wrongly added a relay would
    /// change what the next case starts from.
    @Test func anInvalidRelayIsRejected() async {
        let inputs = [("", "4242"), ("   ", "4242"), ("host.example", "0"), ("host.example", "65536"),
                      ("host.example", "port"), ("two words", "4242"), ("host.example", "")]
        for (host, port) in inputs {
            let store = makeStore(RelaySettingsFeature.State(newHost: host, newPort: port))
            await store.send(.addTapped) {
                $0.error = RelaySettingsFeature.invalidRelayMessage
            }
            #expect(store.state.relays == [.gaefu], "host \(host.debugDescription) port \(port.debugDescription)")
        }
    }

    @Test func theBoundaryPortsAreAccepted() async {
        for port in ["1", "65535"] {
            @Shared(.relays) var stored
            $stored.withLock { $0 = [.gaefu] }
            let store = makeStore(RelaySettingsFeature.State(newHost: "edge.example", newPort: port))
            await store.send(.addTapped) {
                $0.$relays.withLock { $0 = [.gaefu, MeshRelay(host: "edge.example", port: UInt16(port)!)] }
                $0.newHost = ""
                $0.newPort = "4242"
            }
        }
    }

    @Test func aRelayAlreadyListedIsNotAddedTwiceEvenIfDisabled() async {
        let store = makeStore(RelaySettingsFeature.State(newHost: "gaefu.ddns.net", newPort: "4242"))
        await store.send(.toggleEnabled(id: MeshRelay.gaefu.id)) {
            $0.$relays.withLock { $0[0].enabled = false }
        }
        await store.send(.addTapped) {
            $0.error = RelaySettingsFeature.duplicateRelayMessage
        }
    }

    @Test func removingARelay() async {
        @Shared(.relays) var stored
        $stored.withLock { $0 = [.gaefu, other] }
        let store = makeStore()
        await store.send(.removeTapped(id: MeshRelay.gaefu.id)) {
            $0.$relays.withLock { $0 = [other] }
        }
        await store.send(.removeAtOffsets(IndexSet(integer: 0))) {
            $0.$relays.withLock { $0 = [] }
        }
        #expect(stored.isEmpty)
    }

    @Test func togglingARelayDisablesAndReenablesIt() async {
        let store = makeStore()
        await store.send(.toggleEnabled(id: MeshRelay.gaefu.id)) {
            $0.$relays.withLock { $0[0].enabled = false }
        }
        await store.send(.toggleEnabled(id: MeshRelay.gaefu.id)) {
            $0.$relays.withLock { $0[0].enabled = true }
        }
    }

    @Test func resetRestoresTheDefault() async {
        @Shared(.relays) var stored
        $stored.withLock { $0 = [other] }
        let store = makeStore()
        await store.send(.resetToDefaultTapped) {
            $0.$relays.withLock { $0 = [.gaefu] }
        }
    }

    @Test func theListIsStoredAsJSONInUserDefaults() throws {
        @Dependency(\.defaultAppStorage) var defaults
        @Shared(.relays) var stored
        $stored.withLock { $0 = [other] }
        let raw = try #require(defaults.data(forKey: "reticasocialRelays"))
        let decoded = try JSONDecoder().decode([MeshRelay].self, from: raw)
        #expect(decoded == [other])
    }
}

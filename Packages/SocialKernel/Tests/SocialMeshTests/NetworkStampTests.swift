import Foundation
import Testing
import ComposableArchitecture
import ReTiCA
import ReTiCANode
import ReTiCAInterfaces
import ReTiCATransport
import SocialKernel
import SocialNotify
@testable import SocialMesh

// RNS 1.6.2 nodes drop an unstamped announce, path request or link request. The node turns stamping
// on for all three at `.start`, before the endpoint starts. ReTiCA mines our sync destination's stamp
// at its first announce and holds announces until then; MeshRoot saves it and hands it back at the
// next `.start`, before the endpoint starts, so only an identity's first launch waits.
//
//   policy   launch     saved stamp   expected
//   on       first      none          three switches on; one search; stamp saved; first announce carries it
//   on       relaunch   the saved one rehydrated before `.endpoint(.start)`; no search; announce carries it
//   off      first      none          switches stay off (every test not about stamping runs this way)

private let tcp = InterfaceID("tcp")

private enum Seen: Equatable {
    case rehydrate(Data)
    case start
    case announced(stamp: Data?)
}

private final class Searches: Sendable {
    let count = LockIsolated(0)
    var generator: DestinationStampGenerator {
        DestinationStampGenerator { material, cost in
            self.count.withValue { $0 += 1 }
            return await NetworkStamp.generate(material: material, cost: cost)
        }
    }
}

@MainActor
private func stampStore(identity: Identity, policy: NetworkStampPolicy, stamps: DestinationStampStore,
                        searches: Searches, log: LockIsolated<[Seen]>) -> TestStoreOf<MeshRoot> {
    var endpoint = TransportEndpoint.State.tcp(TCPEndpoint.State(host: "h", port: 4242, reconnectOnDrop: false))
    // The production value is 25, about half a minute in a debug build; the value changes only the
    // search's length.
    endpoint.transport.destinationValue = 8
    let ours = SocialSyncDestination.hash(forIdentityHash: identity.hash)
    let store = TestStore(initialState: MeshRoot.State(identity: identity, endpoint: endpoint)) {
        CombineReducers {
            Reduce<MeshRoot.State, MeshRoot.Action> { _, action in
                switch action {
                case let .endpoint(.rehydrateDestinationStamp(hash, _)):
                    log.withValue { $0.append(.rehydrate(hash)) }
                case .endpoint(.start):
                    log.withValue { $0.append(.start) }
                case let .endpoint(.transport(.delegate(.transmit(_, raw)))):
                    if let packet = Packet(raw: raw), packet.packetType == .announce, packet.destinationHash == ours {
                        let parsed = Announce.parse(payload: packet.payload, destinationHash: ours,
                                                    contextFlagSet: packet.contextFlag, requiredStampValue: 8)
                        log.withValue { $0.append(.announced(stamp: parsed?.stamp)) }
                    }
                default:
                    break
                }
                return .none
            }
            MeshRoot()
        }
    } withDependencies: {
        $0.continuousClock = TestClock()
        $0.date = .constant(Date(timeIntervalSince1970: 1_790_000_000))
        $0.transportDate = .constant(Date(timeIntervalSince1970: 1_790_000_000))
        $0.uuid = .incrementing
        $0.randomBytes = .liveValue
        $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } }, send: { _ in }, close: {})
        $0.networkStampPolicy = policy
        $0.destinationStampStore = stamps
        $0.destinationStampGenerator = searches.generator
        $0.pathRequestStampGenerator = .liveValue
    }
    store.exhaustivity = .off
    return store
}

@MainActor
private func startAndConnect(_ store: TestStoreOf<MeshRoot>) async {
    await store.send(.start)
    await store.receive { if case .endpoint(.start) = $0 { return true }; return false }
    await store.send(.endpoint(.transport(.interfaceConnected(tcp, .tcp))))
}

@MainActor
private func waitForAnnounce(_ log: LockIsolated<[Seen]>) async {
    for _ in 0..<500 where !log.value.contains(where: { if case .announced = $0 { return true }; return false }) {
        try? await Task.sleep(for: .milliseconds(10))
    }
}

@MainActor
private func settle(_ store: TestStoreOf<MeshRoot>) async {
    await store.send(.stop)
    await store.skipReceivedActions(strict: false)
}

@Suite("Network stamps")
@MainActor
struct NetworkStampTests {

    @Test(".start with the policy on stamps announces, path requests and every link request before the endpoint starts; off leaves all three off")
    func policyTurnsOnTheThreeSwitchesBeforeStart() async {
        let log = LockIsolated<[Seen]>([])
        let on = stampStore(identity: Identity(), policy: .on, stamps: .inert, searches: Searches(), log: log)
        await on.send(.start)
        #expect(on.state.endpoint.transport.stampDestinations, "announces are stamped")
        #expect(on.state.endpoint.transport.stampPathRequests, "path requests are stamped")
        #expect(on.state.endpoint.linkPlane.alwaysStampLinkRequests, "every link request is stamped")
        // Set in the same reduce that sends `.endpoint(.start)`, so before it.
        await on.receive { if case .endpoint(.start) = $0 { return true }; return false }
        await settle(on)

        let off = stampStore(identity: Identity(), policy: .off, stamps: .inert, searches: Searches(), log: log)
        await off.send(.start)
        #expect(!off.state.endpoint.transport.stampDestinations)
        #expect(!off.state.endpoint.transport.stampPathRequests)
        #expect(!off.state.endpoint.linkPlane.alwaysStampLinkRequests)
        await settle(off)
    }

    @Test("the sync destination's stamp is mined once, saved, and rehydrated before the next start, which mines none")
    func destinationStampIsMinedOnceSavedAndRehydrated() async throws {
        let stamps = DestinationStampStore.memory()
        let me = Identity()
        let ours = SocialSyncDestination.hash(forIdentityHash: me.hash)

        // --- First start: no saved stamp ---
        let log1 = LockIsolated<[Seen]>([])
        let searches1 = Searches()
        let store1 = stampStore(identity: me, policy: .on, stamps: stamps, searches: searches1, log: log1)
        await startAndConnect(store1)
        await waitForAnnounce(log1)
        await settle(store1)

        #expect(!log1.value.contains(.rehydrate(ours)), "nothing saved, nothing rehydrated")
        #expect(searches1.count.value == 1, "one search, at the first announce")
        let saved = try #require(stamps.load(ours), "the mined stamp is saved")
        #expect(log1.value.contains(.announced(stamp: saved)), "the first announce carries it")
        #expect(!log1.value.contains(.announced(stamp: nil)), "and none went out without it")

        // --- Relaunch: a new store, the same identity and saved stamps ---
        let log2 = LockIsolated<[Seen]>([])
        let searches2 = Searches()
        let store2 = stampStore(identity: me, policy: .on, stamps: stamps, searches: searches2, log: log2)
        await startAndConnect(store2)
        await waitForAnnounce(log2)
        await settle(store2)

        let rehydrateAt = try #require(log2.value.firstIndex(of: .rehydrate(ours)))
        let startAt = try #require(log2.value.firstIndex(of: .start))
        #expect(rehydrateAt < startAt, "the stamp reaches Transport before any interface can come up")
        #expect(searches2.count.value == 0, "no search on a relaunch")
        #expect(log2.value.contains(.announced(stamp: saved)), "the relaunch's announce carries the saved stamp")
    }
}

import Foundation
import ComposableArchitecture
import SocialKernel
import SocialStore
import SocialMeshTestSupport
@testable import SocialFeatures

/// Several phones on one in-memory network, for scenario tests (`docs/testing/audience-scenarios.md`).
///
/// Each phone is a real `SyncFeature` store, a real in-memory SQLite `RecordStore`, an ephemeral
/// `Signer` and a `MeshClient` from `InMemoryFabric`. Only the edges are fake: the network, the
/// clock (one `TestClock` for every phone), identity.
///
/// Not modelled (a pass says nothing about these): real packet encryption and wire sizes beyond the
/// inline/nudge check, Link timing, path discovery, the hub and APNs, friendship (set directly, see
/// `befriend`), the feed fold and UI, relaunch.
@MainActor
final class SocialWorld {
    let fabric = InMemoryFabric()
    let clock = TestClock()
    /// Wall clock every phone reads: issuedAt values sit just before it, inside the have-set window.
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private(set) var phones: [Phone] = []
    private var nextIssuedAt: UInt64 = 1_800_000_000_000 - 1_000_000

    func issuedAt() -> UInt64 {
        nextIssuedAt += 1
        return nextIssuedAt
    }

    func phone(_ name: String) -> Phone {
        let phone = Phone(name: name, world: self)
        phones.append(phone)
        return phone
    }

    /// Advances the shared clock in 500 ms steps until nothing has changed for 5 virtual seconds
    /// (longer than the 1 s + 3 s pull retries), or 120 virtual seconds pass.
    func settle() async {
        var last = await fingerprint()
        var stableSteps = 0
        for _ in 0..<240 {
            for _ in 0..<5 { await Task.yield() }
            try? await Task.sleep(for: .milliseconds(3))
            await clock.advance(by: .milliseconds(500))
            for _ in 0..<5 { await Task.yield() }
            try? await Task.sleep(for: .milliseconds(3))
            let now = await fingerprint()
            if now == last {
                stableSteps += 1
                if stableSteps >= 10 { return }
            } else {
                stableSteps = 0
                last = now
            }
        }
    }

    private func fingerprint() async -> [Int] {
        var out: [Int] = []
        for phone in phones {
            out.append(fabric.deliveries(to: phone.me))
            out.append(fabric.pulls(by: phone.me))
            out.append(await phone.storedCount())
            out.append(phone.store.withState { $0.held.count + $0.pendingNudges.count })
        }
        return out
    }

    /// Packets delivered to and pulls made by every phone, summed: for cost assertions.
    var totalDeliveries: Int { phones.reduce(0) { $0 + fabric.deliveries(to: $1.me) } }
    var totalPulls: Int { phones.reduce(0) { $0 + fabric.pulls(by: $1.me) } }
}

@MainActor
final class Phone {
    let name: String
    let signer = Signer.ephemeral()
    var me: IdentityHash { signer.identity }
    let recordStore: RecordStore
    let store: StoreOf<SyncFeature>
    private unowned let world: SocialWorld
    private var revisions: [CircleID: (kind: CircleKind, name: String, revision: UInt64, nonce: CircleNonce?)] = [:]
    private var friends: Set<IdentityHash> = []

    init(name: String, world: SocialWorld) {
        self.name = name
        self.world = world
        let recordStore = try! RecordStore.inMemory()
        self.recordStore = recordStore
        let mesh = world.fabric.register(signer.identity)
        let me = signer.identity
        store = Store(initialState: SyncFeature.State(me: me)) {
            SyncFeature()
        } withDependencies: { [clock = world.clock] in
            $0.meshClient = mesh
            $0.recordStore = recordStore
            $0.continuousClock = clock
            $0.date = .constant(SocialWorld.now)
        }
        store.send(.start)
    }

    // MARK: - What a person does

    /// Creates a circle owned by me with `members` (I am added) and publishes its first roster.
    /// A Friends circle gets my Friends id; any other kind an id minted from me and a fresh nonce,
    /// as the app does, so every member can check I own it.
    @discardableResult
    func createCircle(_ name: String, kind: CircleKind, members: [Phone]) async -> CircleID {
        let id: CircleID
        let nonce: CircleNonce?
        if kind == .friends {
            (id, nonce) = (FriendsCircle.id(of: me), nil)
        } else {
            (id, nonce) = CircleID.mint(owner: me)
        }
        revisions[id] = (kind, name, 0, nonce)
        await setRoster(id, members: members)
        return id
    }

    /// Publishes the next roster revision of my circle `circle` with `members` (I am added).
    func setRoster(_ circle: CircleID, members: [Phone]) async {
        guard let current = revisions[circle] else { fatalError("\(name) does not own \(circle)") }
        let revision = current.revision + 1
        revisions[circle] = (current.kind, current.name, revision, current.nonce)
        let body = RosterBody(circle: circle, kind: current.kind, name: current.name,
                              members: [me] + members.map(\.me), revision: revision, nonce: current.nonce)
        publish(try! signer.sign(body, kind: .roster, scope: .circle(circle), issuedAt: world.issuedAt()))
    }

    @discardableResult
    func post(_ text: String, to scope: SocialKernel.Scope) async -> RecordID {
        let record = try! signer.sign(PostBody(text: text), kind: .post, scope: scope, issuedAt: world.issuedAt())
        publish(record)
        return record.id
    }

    /// Whether the record is on this phone (what the feed would show).
    func sees(_ id: RecordID) async -> Bool {
        ((try? await recordStore.record(id)) ?? nil) != nil
    }

    func goOffline() { world.fabric.setOnline(me, false) }
    func comeOnline() { world.fabric.setOnline(me, true) }

    /// Mutual friendship, set directly (plan 4 owns the friendship fold), then both catch up as the
    /// app will on accepting a request.
    func befriend(_ other: Phone) {
        friends.insert(other.me)
        other.friends.insert(me)
        store.send(.friendsChanged(friends))
        other.store.send(.friendsChanged(other.friends))
        store.send(.catchUp)
        other.store.send(.catchUp)
    }

    func unfriend(_ other: Phone) {
        friends.remove(other.me)
        other.friends.remove(me)
        store.send(.friendsChanged(friends))
        other.store.send(.friendsChanged(other.friends))
    }

    /// Ask `server` for `scope` explicitly (opening a profile, or a member trying a circle).
    func pull(_ scope: SocialKernel.Scope, from server: Phone) {
        store.send(.pullScope(scope, from: server.me))
    }

    // MARK: - Internals

    private func publish<Body>(_ record: SignedRecord<Body>) {
        guard let envelope = RecordEnvelope(record) else { fatalError("record does not verify") }
        store.send(.publish(envelope))
    }

    func storedCount() async -> Int {
        (try? await recordStore.all(RecordKind.allCases).count) ?? 0
    }
}

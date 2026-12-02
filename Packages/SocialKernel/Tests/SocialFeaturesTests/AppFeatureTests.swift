import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
import SocialStore
@testable import SocialFeatures

@MainActor
@Suite struct AppFeatureTests {
    let signer = Signer.ephemeral()
    let recordStore: RecordStore
    let now = Date(timeIntervalSince1970: 1_764_547_200)

    init() throws {
        recordStore = try RecordStore.inMemory()
    }

    func makeStore(_ state: AppFeature.State) -> TestStoreOf<AppFeature> {
        TestStore(initialState: state) {
            AppFeature()
        } withDependencies: { [signer, recordStore, now] in
            $0.signer = signer
            $0.recordStore = recordStore
            $0.date.now = now
        }
    }

    func profiles() async throws -> [SignedRecord<ProfileBody>] {
        try await recordStore.records(.publicLog(signer.identity))
            .filter { $0.kind == .profile }
            .compactMap { $0.decode(ProfileBody.self) }
    }

    @Test func taskWithNoProfilePresentsOnboarding() async {
        let store = makeStore(AppFeature.State(me: signer.identity))
        await store.send(.task)
        await store.receive(\.profileLoaded) {
            $0.onboarding = OnboardingFeature.State(me: signer.identity)
        }
    }

    @Test func taskWithAProfileSetsTheNameAndPresentsNothing() async throws {
        let record = try signer.sign(ProfileBody(displayName: "Grace"), kind: .profile,
                                     scope: .publicLog(signer.identity), issuedAt: 5)
        _ = try await recordStore.append(try #require(RecordEnvelope(record)), 5)
        let store = makeStore(AppFeature.State(me: signer.identity))
        await store.send(.task)
        await store.receive(\.profileLoaded) {
            $0.displayName = "Grace"
        }
    }

    @Test func theNewestProfileWins() async throws {
        for (name, at) in [("Old", UInt64(5)), ("New", 9), ("Middle", 7)] {
            let record = try signer.sign(ProfileBody(displayName: name), kind: .profile,
                                         scope: .publicLog(signer.identity), issuedAt: at)
            _ = try await recordStore.append(try #require(RecordEnvelope(record)), at)
        }
        let store = makeStore(AppFeature.State(me: signer.identity))
        await store.send(.task)
        await store.receive(\.profileLoaded) {
            $0.displayName = "New"
        }
    }

    @Test(arguments: ["  Ada  ", String(repeating: "b", count: 40)])
    func submittingAValidNameAppendsOneVerifiedProfile(raw: String) async throws {
        let expected = raw.trimmingCharacters(in: .whitespaces)
        let store = makeStore(AppFeature.State(me: signer.identity,
                                               onboarding: OnboardingFeature.State(me: signer.identity)))
        await store.send(.onboarding(.presented(.binding(.set(\.name, raw))))) {
            $0.onboarding?.name = raw
        }
        await store.send(.onboarding(.presented(.submitTapped))) {
            $0.onboarding?.isSaving = true
        }
        await store.receive(\.onboarding.presented.delegate) {
            $0.displayName = expected
            $0.onboarding = nil
        }

        let stored = try await profiles()
        #expect(stored.count == 1)
        let profile = try #require(stored.first)
        #expect(profile.verify())
        #expect(profile.body.displayName == expected)
        #expect(profile.author == signer.identity)
        #expect(profile.scope == .publicLog(signer.identity))
        #expect(profile.issuedAt == 1_764_547_200_000)
    }

    @Test(arguments: ["", "   \n ", String(repeating: "a", count: 41)])
    func anInvalidNameIsRejectedAndAppendsNothing(raw: String) async throws {
        let store = makeStore(AppFeature.State(me: signer.identity,
                                               onboarding: OnboardingFeature.State(me: signer.identity)))
        if !raw.isEmpty {
            await store.send(.onboarding(.presented(.binding(.set(\.name, raw))))) {
                $0.onboarding?.name = raw
            }
        }
        await store.send(.onboarding(.presented(.submitTapped))) {
            $0.onboarding?.error = OnboardingFeature.invalidNameMessage
        }
        #expect(try await recordStore.isEmpty())
    }

    @Test func tabSelection() async {
        let store = makeStore(AppFeature.State(me: signer.identity, displayName: "Ada"))
        await store.send(.tabSelected(.me)) {
            $0.tab = .me
        }
    }
}

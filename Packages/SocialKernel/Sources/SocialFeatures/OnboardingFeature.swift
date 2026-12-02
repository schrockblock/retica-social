import Foundation
import ComposableArchitecture
import SocialKernel
import SocialStore

/// First run: asks for a display name, signs a `profile` record in my public log and stores it.
@Reducer
public struct OnboardingFeature {
    @ObservableState
    public struct State: Equatable {
        public var me: IdentityHash
        public var name: String
        public var error: String?
        public var isSaving: Bool

        public init(me: IdentityHash, name: String = "", error: String? = nil, isSaving: Bool = false) {
            self.me = me
            self.name = name
            self.error = error
            self.isSaving = isSaving
        }
    }

    public enum Action: BindableAction {
        case binding(BindingAction<State>)
        case submitTapped
        case saveFailed(String)
        case delegate(Delegate)

        public enum Delegate: Equatable {
            /// The profile record is stored; the name is the trimmed one it carries.
            case completed(displayName: String)
        }
    }

    public static let invalidNameMessage = "Enter a name of 1 to 40 characters."

    @Dependency(\.signer) var signer
    @Dependency(\.recordStore) var recordStore
    @Dependency(\.date.now) var now

    public init() {}

    public var body: some ReducerOf<Self> {
        BindingReducer()
        Reduce { state, action in
            switch action {
            case .binding:
                state.error = nil
                return .none

            case .submitTapped:
                guard !state.isSaving else { return .none }
                guard let name = ProfileBody.validDisplayName(state.name) else {
                    state.error = Self.invalidNameMessage
                    return .none
                }
                state.error = nil
                state.isSaving = true
                let me = state.me
                let issuedAt = UInt64(max(0, now.timeIntervalSince1970 * 1000))
                return .run { [signer, recordStore] send in
                    do {
                        let record = try signer.sign(
                            ProfileBody(displayName: name), kind: .profile, scope: .publicLog(me), issuedAt: issuedAt)
                        guard let envelope = RecordEnvelope(record) else {
                            await send(.saveFailed("The profile could not be signed."))
                            return
                        }
                        _ = try await recordStore.append(envelope, issuedAt)
                        await send(.delegate(.completed(displayName: name)))
                    } catch {
                        await send(.saveFailed(error.localizedDescription))
                    }
                }

            case let .saveFailed(message):
                state.isSaving = false
                state.error = message
                return .none

            case .delegate:
                state.isSaving = false
                return .none
            }
        }
    }
}

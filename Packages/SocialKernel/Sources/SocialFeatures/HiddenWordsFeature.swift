import Foundation
import ComposableArchitecture
import SocialNotify

/// Where the hidden words are kept: this device only, never published.
public struct HiddenWordsStore: Sendable {
    public var load: @Sendable () -> HiddenWords
    public var save: @Sendable (HiddenWords) -> Void

    public init(load: @escaping @Sendable () -> HiddenWords, save: @escaping @Sendable (HiddenWords) -> Void) {
        self.load = load
        self.save = save
    }

    public static let key = "hiddenWords"

    /// The entries, newest first, in `UserDefaults.standard`.
    public static let userDefaults = HiddenWordsStore(
        load: { HiddenWords(UserDefaults.standard.stringArray(forKey: key) ?? []) },
        save: { UserDefaults.standard.set($0.entries, forKey: key) })

    /// Kept in memory: survives "relaunch" within one value, for tests.
    public static func inMemory(_ initial: HiddenWords = HiddenWords()) -> HiddenWordsStore {
        let saved = LockIsolated(initial)
        return HiddenWordsStore(load: { saved.value }, save: { saved.setValue($0) })
    }
}

extension HiddenWordsStore: DependencyKey {
    public static let liveValue = HiddenWordsStore.userDefaults
    public static var testValue: HiddenWordsStore { .inMemory() }
}

extension DependencyValues {
    public var hiddenWordsStore: HiddenWordsStore {
        get { self[HiddenWordsStore.self] }
        set { self[HiddenWordsStore.self] = newValue }
    }
}

/// Me tab > "Hidden words": the words and phrases whose posts, comments and group invitations I
/// don't see. It also holds the list for the whole app: `AppFeature` loads it at launch and applies
/// it everywhere on `delegate(.changed)`.
@Reducer
public struct HiddenWordsFeature {
    @ObservableState
    public struct State: Equatable {
        public var words: HiddenWords
        public var newWord: String
        public var error: String?

        public init(words: HiddenWords = HiddenWords(), newWord: String = "", error: String? = nil) {
            self.words = words
            self.newWord = newWord
            self.error = error
        }
    }

    public enum Action: BindableAction {
        case binding(BindingAction<State>)
        case addTapped
        case removeTapped(String)
        case delegate(Delegate)

        @CasePathable
        public enum Delegate: Equatable {
            /// `words` changed: keep it and apply it everywhere.
            case changed
        }
    }

    public static let emptyMessage = "Type a word or phrase to hide."
    public static let duplicateMessage = "That's already in the list."
    public static let tooLongMessage = "Use \(HiddenWords.maxLength) characters or fewer."

    public init() {}

    public var body: some ReducerOf<Self> {
        BindingReducer()
        Reduce { state, action in
            switch action {
            case .binding:
                state.error = nil
                return .none

            case .addTapped:
                switch state.words.add(state.newWord) {
                case .added:
                    state.newWord = ""
                    state.error = nil
                    return .send(.delegate(.changed))
                case .empty:
                    state.error = Self.emptyMessage
                case .duplicate:
                    state.error = Self.duplicateMessage
                case .tooLong:
                    state.error = Self.tooLongMessage
                }
                return .none

            case let .removeTapped(entry):
                guard state.words.entries.contains(entry) else { return .none }
                state.words.remove(entry)
                state.error = nil
                return .send(.delegate(.changed))

            case .delegate:
                return .none
            }
        }
    }
}

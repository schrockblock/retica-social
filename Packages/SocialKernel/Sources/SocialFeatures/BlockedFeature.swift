import Foundation
import ComposableArchitecture
import SocialKernel
import SocialStore

/// Me tab > "Blocked people": everyone I blocked, newest first, each with Unblock, or an empty
/// state. It also holds the block list for the whole app (`AppFeature` keeps `rows` current and
/// reads `people` from it); Unblock is handed up as `delegate(.unblock)` and carried out there.
@Reducer
public struct BlockedFeature {
    @ObservableState
    public struct State: Equatable {
        /// Newest block first.
        public var rows: [BlockedPerson]
        /// Names for the rows.
        public var names: People

        public init(rows: [BlockedPerson] = [], names: People = People()) {
            self.rows = rows
            self.names = names
        }

        /// Everyone blocked.
        public var people: Set<IdentityHash> { Set(rows.map(\.person)) }
        public var isEmpty: Bool { rows.isEmpty }

        public func contains(_ person: IdentityHash) -> Bool {
            rows.contains { $0.person == person }
        }

        public func name(of person: IdentityHash) -> String { names.name(of: person) }

        /// "Blocked 2 Dec 2026" style dates are the view's job; this is the moment.
        public func blockedAt(_ person: IdentityHash) -> Date? {
            rows.first { $0.person == person }.map { Date(timeIntervalSince1970: TimeInterval($0.blockedAt) / 1000) }
        }

        public static let emptyTitle = "No one blocked"
        public static let emptyMessage = "People you block appear here. They aren't told."
    }

    public enum Action {
        case unblockTapped(IdentityHash)
        case delegate(Delegate)

        @CasePathable
        public enum Delegate: Equatable {
            case unblock(IdentityHash)
        }
    }

    public init() {}

    public var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {
            case let .unblockTapped(person):
                guard state.contains(person) else { return .none }
                return .send(.delegate(.unblock(person)))
            case .delegate:
                return .none
            }
        }
    }
}

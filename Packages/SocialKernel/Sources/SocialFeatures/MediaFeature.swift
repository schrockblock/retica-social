import Foundation
import ComposableArchitecture
import SocialKernel
import SocialStore

/// Photos' one decision-maker: what to fetch, from whom, what to serve and what to evict. Screens
/// only report what is visible and read which blobs are held.
///
/// This is the shell: the state and actions the screens and the sync layer code against. The
/// behaviour arrives with the photos plan's Task 3; until then every action does nothing.
@Reducer
public struct MediaFeature {
    @ObservableState
    public struct State: Equatable {
        /// Blobs whose bytes are in the blob store.
        public var held: Set<BlobID> = []
        /// Blobs being fetched, with progress from 0 to 1.
        public var fetching: [BlobID: Double] = [:]
        /// Blobs every candidate failed to give; retried when one becomes reachable, or on a tap.
        public var failed: Set<BlobID> = []

        public init(held: Set<BlobID> = [], fetching: [BlobID: Double] = [:], failed: Set<BlobID> = []) {
            self.held = held
            self.fetching = fetching
            self.failed = failed
        }
    }

    public enum Action: Equatable {
        /// Load what is held and start serving.
        case start
        /// A post with photos was stored; `from` is the peer it came from. Fetches its thumbnails.
        case postStored(RecordID, from: IdentityHash?)
        /// The photo posts on screen, followed by the next `MediaLimits.prefetchBelow` photo posts
        /// below them (the caller adds those). Fetches `screen` for each.
        case postsVisible([RecordID])
        /// A photo was opened in the viewer. Fetches `full`.
        case photoOpened(RecordID, index: Int)
        case retryTapped(BlobID)
        case retracted(RecordID)
        case blocked(IdentityHash)
        case peerReachable(IdentityHash)
        case transportOnline
        /// Blobs that came with a pull (`SyncReply.blobs`).
        case thumbsArrived([Data])
        case fetched(BlobID)
        case fetchFailed(BlobID)
        case progressed(BlobID, Double)
    }

    public init() {}

    public var body: some ReducerOf<Self> {
        Reduce { _, _ in .none }
    }
}

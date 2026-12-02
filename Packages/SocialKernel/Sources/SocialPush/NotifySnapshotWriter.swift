import ComposableArchitecture
import Foundation
import SocialNotify

/// Writes the snapshot the notification service extension reads to decide a banner.
///
/// Reducers call `write` whenever friends, circles, names, blocked people, known keys or my
/// recent posts change. The live value writes to the app group; the default is a no-op so
/// tests and previews never touch a shared container.
public struct NotifySnapshotWriter: Sendable {
    public var write: @Sendable (NotifySnapshot) async -> Void

    public init(write: @escaping @Sendable (NotifySnapshot) async -> Void) {
        self.write = write
    }

    public static let noop = NotifySnapshotWriter { _ in }

    /// Writes to the app-group container; does nothing if the container is unavailable.
    public static let appGroup = NotifySnapshotWriter { snapshot in
        guard let store = NotifySnapshotStore.appGroup() else { return }
        _ = try? store.save(snapshot)
    }
}

extension NotifySnapshotWriter: DependencyKey {
    public static let liveValue = NotifySnapshotWriter.noop
    public static let testValue = NotifySnapshotWriter.noop
}

extension DependencyValues {
    public var notifySnapshotWriter: NotifySnapshotWriter {
        get { self[NotifySnapshotWriter.self] }
        set { self[NotifySnapshotWriter.self] = newValue }
    }
}

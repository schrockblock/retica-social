import Foundation
import ComposableArchitecture
import SocialKernel

/// The groups I accepted after someone else added me (`GroupsFeature`'s pending step). Local to
/// this device and never published: Accept only stops hiding the group here.
///
/// The live value keeps the ids in `UserDefaults` under `key`; tests get a fresh in-memory value.
/// To remove the accept step, drop this file, `GroupsFeature.State.accepted`/`pending` and the
/// `acceptTapped`/`declineTapped` actions, and let `visibleGroups()` list every group I am in.
public struct GroupAcceptances: Sendable {
    public var load: @Sendable () -> Set<CircleID>
    public var save: @Sendable (Set<CircleID>) -> Void

    public init(load: @escaping @Sendable () -> Set<CircleID>, save: @escaping @Sendable (Set<CircleID>) -> Void) {
        self.load = load
        self.save = save
    }

    public static let key = "groups.accepted"

    /// Lowercase circle ids in `UserDefaults.standard`.
    public static let userDefaults = GroupAcceptances(
        load: {
            let hexes = UserDefaults.standard.stringArray(forKey: key) ?? []
            return Set(hexes.compactMap { CircleID(hex: $0) })
        },
        save: { ids in
            UserDefaults.standard.set(ids.map(\.hex).sorted(), forKey: key)
        })

    /// Kept in memory: survives "relaunch" within one value, for tests.
    public static func inMemory(_ initial: Set<CircleID> = []) -> GroupAcceptances {
        let saved = LockIsolated(initial)
        return GroupAcceptances(load: { saved.value }, save: { ids in saved.setValue(ids) })
    }
}

extension GroupAcceptances: DependencyKey {
    public static let liveValue = GroupAcceptances.userDefaults
    public static var testValue: GroupAcceptances { .inMemory() }
}

extension DependencyValues {
    public var groupAcceptances: GroupAcceptances {
        get { self[GroupAcceptances.self] }
        set { self[GroupAcceptances.self] = newValue }
    }
}

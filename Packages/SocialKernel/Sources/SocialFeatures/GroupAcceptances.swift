import Foundation
import ComposableArchitecture
import SocialKernel

/// Local marks about public groups that must survive a relaunch: joins still waiting for the
/// group's charter, and invitations I declined. Never published.
public struct GroupMarks: Codable, Equatable, Sendable {
    /// Joins I started whose charter has not arrived yet, by circle id.
    public var joining: [GroupsFeature.Joining]
    /// Invitations I declined (by group): hidden, and nothing is sent.
    public var declined: Set<CircleID>

    public init(joining: [GroupsFeature.Joining] = [], declined: Set<CircleID> = []) {
        self.joining = joining.sorted { $0.pointer.circle < $1.pointer.circle }
        self.declined = declined
    }
}

/// The groups I accepted after someone else added me (`GroupsFeature`'s pending step), and the
/// public-group marks (`GroupMarks`: joins in progress, declined invitations). Local to this
/// device and never published: Accept only stops hiding the group here.
///
/// The live value keeps the ids in `UserDefaults` under `key` and the marks as JSON under
/// `marksKey`; tests get a fresh in-memory value. To remove the accept step, drop
/// `GroupsFeature.State.accepted`/`pending` and the `acceptTapped`/`declineTapped` actions, and let
/// `visibleGroups()` list every group I am in.
public struct GroupAcceptances: Sendable {
    public var load: @Sendable () -> Set<CircleID>
    public var save: @Sendable (Set<CircleID>) -> Void
    public var loadMarks: @Sendable () -> GroupMarks
    public var saveMarks: @Sendable (GroupMarks) -> Void

    /// Accept marks only; the public-group marks are not kept.
    public init(load: @escaping @Sendable () -> Set<CircleID>, save: @escaping @Sendable (Set<CircleID>) -> Void) {
        self.init(load: load, save: save, loadMarks: { GroupMarks() }, saveMarks: { _ in })
    }

    public init(load: @escaping @Sendable () -> Set<CircleID>, save: @escaping @Sendable (Set<CircleID>) -> Void,
                loadMarks: @escaping @Sendable () -> GroupMarks, saveMarks: @escaping @Sendable (GroupMarks) -> Void) {
        self.load = load
        self.save = save
        self.loadMarks = loadMarks
        self.saveMarks = saveMarks
    }

    public static let key = "groups.accepted"
    public static let marksKey = "groups.marks"

    /// Lowercase circle ids, and the marks as JSON, in `UserDefaults.standard`.
    public static let userDefaults = GroupAcceptances(
        load: {
            let hexes = UserDefaults.standard.stringArray(forKey: key) ?? []
            return Set(hexes.compactMap { CircleID(hex: $0) })
        },
        save: { ids in
            UserDefaults.standard.set(ids.map(\.hex).sorted(), forKey: key)
        },
        loadMarks: {
            guard let data = UserDefaults.standard.data(forKey: marksKey),
                  let marks = try? JSONDecoder().decode(GroupMarks.self, from: data)
            else { return GroupMarks() }
            return marks
        },
        saveMarks: { marks in
            guard let data = try? JSONEncoder().encode(marks) else { return }
            UserDefaults.standard.set(data, forKey: marksKey)
        })

    /// Kept in memory: survives "relaunch" within one value, for tests.
    public static func inMemory(_ initial: Set<CircleID> = [], marks: GroupMarks = GroupMarks()) -> GroupAcceptances {
        let saved = LockIsolated(initial)
        let savedMarks = LockIsolated(marks)
        return GroupAcceptances(load: { saved.value }, save: { ids in saved.setValue(ids) },
                                loadMarks: { savedMarks.value }, saveMarks: { savedMarks.setValue($0) })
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

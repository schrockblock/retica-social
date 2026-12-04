import Foundation
import SocialKernel
import SocialNotify

/// Builds the notification extension's `NotifySnapshot` from what the app holds. Pure, so each
/// field's rule is testable on its own; `AppFeature` calls it after launch and after every change
/// to friends, circles, names, known keys or my posts, and writes the result when it differs.
///
/// - `me`, `friends`: my identity and my mutual friends. `blocked`: the people I blocked;
///   `NotifyJudge` silences every packet from them, and they get no name and no key here, even
///   when they are a co-member or a requester.
/// - `circles`: the newest roster of every circle I hold that is not dissolved (my own Friends
///   circle, my friends' Friends circles, my groups), except `hidden` ones: groups pending my
///   Accept, and groups I left. Their posts must not produce banners.
/// - `names`: the display name (from the newest profile, when valid) of every friend, every member
///   of a listed circle, and everyone with a pending request to me.
/// - `myPosts`: my newest `myPostsLimit` post ids, for "commented on your post".
/// - `keys`: the public key, when known, of every friend and every co-member of a listed circle I
///   am in, so the extension can verify their nudges.
public enum NotifySnapshotBuilder {
    public static let myPostsLimit = 200

    public static func build(
        me: IdentityHash,
        friends: Set<IdentityHash>,
        blocked: Set<IdentityHash>,
        requesters: [IdentityHash],
        people: People,
        book: CircleBook,
        hidden: Set<CircleID>,
        myPosts: [RecordID],
        keys: [IdentityHash: Data]
    ) -> NotifySnapshot {
        var circles: [String: NotifySnapshot.CircleInfo] = [:]
        var members: Set<IdentityHash> = []
        var coMembers: Set<IdentityHash> = []
        for circle in book.circles.values where !circle.dissolved && !hidden.contains(circle.id) {
            // Task 7 replaces this: a public (`open`) circle is listed as a group of its
            // participants until NotifySnapshot learns the `open` kind and "large".
            let kernelKind = circle.kind == .open ? CircleKind.group : circle.kind
            guard let kind = NotifySnapshot.CircleKind(rawValue: kernelKind.rawValue) else { continue }
            let participants = book.participants(of: circle.id)
            circles[circle.id.hex] = NotifySnapshot.CircleInfo(
                name: circle.name, kind: kind, members: participants.sorted().map(\.bytes))
            members.formUnion(participants)
            if participants.contains(me) { coMembers.formUnion(participants) }
        }

        var names: [String: String] = [:]
        for person in friends.union(members).union(requesters) where person != me && !blocked.contains(person) {
            if let name = people.profile(of: person).flatMap({ ProfileBody.validDisplayName($0.displayName) }) {
                names[person.hex] = name
            }
        }

        var snapshotKeys: [String: Data] = [:]
        for person in friends.union(coMembers) where person != me && !blocked.contains(person) {
            if let key = keys[person] { snapshotKeys[person.hex] = key }
        }

        return NotifySnapshot(
            me: me.bytes,
            friends: friends.sorted().map(\.bytes),
            blocked: blocked.subtracting([me]).sorted().map(\.bytes),
            names: names,
            circles: circles,
            myPosts: myPosts.prefix(myPostsLimit).map(\.bytes),
            keys: snapshotKeys)
    }
}

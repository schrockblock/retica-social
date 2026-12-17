import Foundation
import ComposableArchitecture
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
///   Accept, and groups I left. Their posts must not produce banners. A public (`open`) circle is
///   listed only when I take part in it, with its participants as `members`; above
///   `SpreadLimits.largeAbove` participants it is marked `large` and lists no members (there may
///   be 100,000), and its participants get no name or key here.
/// - `names`: the display name (from the newest profile, when valid) of every friend, every member
///   of a listed circle, everyone with a pending request to me, and the host of every event in
///   `going` (who may be a stranger in a large public group).
/// - `myPosts`: my newest `myPostsLimit` post ids, for "commented on your post".
/// - `threads`: the posts in `feedItems` I commented on, by my newest comment first, at most
///   `threadsLimit`, for "also commented" in large public groups.
/// - `keys`: the public key, when known, of every friend and every co-member of a listed circle I
///   am in, so the extension can verify their nudges.
/// - `hiddenWords`: the words I hide, so no banner shows a text that has one.
/// - `going`: every event in `feedItems` I said I am going to that is not over at `now`
///   (`EventDetails.over(in:)`), cancelled or not, with its host (the post's author) and current
///   title, so only the host's change or cancellation of one of them gives a banner. Cancelled
///   events stay until they are over, so a cancellation the app took in before its push still banners.
public enum NotifySnapshotBuilder {
    public static let myPostsLimit = 200
    public static let threadsLimit = 500

    /// `limits` defaults to the `\.spreadLimits` dependency, `now` to `\.date.now` and `calendar`
    /// to `\.calendar` (read only when some item is an event I am going to).
    public static func build(
        me: IdentityHash,
        friends: Set<IdentityHash>,
        blocked: Set<IdentityHash>,
        requesters: [IdentityHash],
        people: People,
        book: CircleBook,
        hidden: Set<CircleID>,
        myPosts: [RecordID],
        keys: [IdentityHash: Data],
        feedItems: [FeedItem] = [],
        hiddenWords: HiddenWords = HiddenWords(),
        limits: SpreadLimits? = nil,
        now: Date? = nil,
        calendar: Calendar? = nil
    ) -> NotifySnapshot {
        @Dependency(\.spreadLimits) var dependencyLimits
        let limits = limits ?? dependencyLimits
        var circles: [String: NotifySnapshot.CircleInfo] = [:]
        var members: Set<IdentityHash> = []
        var coMembers: Set<IdentityHash> = []
        for circle in book.circles.values where !circle.dissolved && !hidden.contains(circle.id) {
            guard let kind = NotifySnapshot.CircleKind(rawValue: circle.kind.rawValue) else { continue }
            if circle.kind == .open {
                guard book.isParticipant(me, in: circle.id) else { continue }
                if Spread.isLarge(participantCount(of: circle, in: book), limits: limits) {
                    circles[circle.id.hex] = NotifySnapshot.CircleInfo(
                        name: circle.name, kind: kind, members: [], large: true)
                    continue
                }
            }
            let participants = book.participants(of: circle.id)
            circles[circle.id.hex] = NotifySnapshot.CircleInfo(
                name: circle.name, kind: kind, members: participants.sorted().map(\.bytes))
            members.formUnion(participants)
            if participants.contains(me) { coMembers.formUnion(participants) }
        }

        let going = going(in: feedItems, now: now, calendar: calendar)
        // The hosts of the events I am going to, so a stranger's change or cancellation (a host in
        // a large public group, which lists no members) names them.
        let hosts = feedItems.filter { going[$0.id.hex] != nil }.map(\.author)

        var names: [String: String] = [:]
        for person in friends.union(members).union(requesters).union(hosts)
        where person != me && !blocked.contains(person) {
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
            threads: threads(me: me, in: feedItems).map(\.bytes),
            keys: snapshotKeys,
            hiddenWords: hiddenWords.entries,
            going: going)
    }

    /// The events in `items` I am going to that are not over at `now` in `calendar`, cancelled or
    /// not, by post id hex. A cancelled one stays (unlike `FeedFold.upcoming`) because the app may
    /// take in the cancellation over the mesh, and rewrite this, before its push arrives. The clock
    /// and calendar dependencies are read only when needed.
    static func going(in items: [FeedItem], now: Date?, calendar: Calendar?) -> [String: NotifySnapshot.GoingInfo] {
        let mine = items.filter { $0.event?.myAnswer == .going }
        guard !mine.isEmpty else { return [:] }
        @Dependency(\.date.now) var dependencyNow
        @Dependency(\.calendar) var dependencyCalendar
        let now = now ?? dependencyNow
        let calendar = calendar ?? dependencyCalendar
        var going: [String: NotifySnapshot.GoingInfo] = [:]
        for item in mine {
            guard let event = item.event, now < event.details.over(in: calendar) else { continue }
            going[item.id.hex] = NotifySnapshot.GoingInfo(host: item.author.bytes, title: event.details.title)
        }
        return going
    }

    /// The posts in `items` I commented on, ordered by my newest comment on each (newest first,
    /// ties by descending post id), at most `threadsLimit`.
    static func threads(me: IdentityHash, in items: [FeedItem]) -> [RecordID] {
        let commented: [(post: RecordID, time: UInt64)] = items.compactMap { item in
            let mine = item.comments.filter { $0.author == me }.map(\.time)
            guard let newest = mine.max() else { return nil }
            return (item.id, newest)
        }
        return commented
            .sorted { $0.time != $1.time ? $0.time > $1.time : $0.post > $1.post }
            .prefix(threadsLimit)
            .map(\.post)
    }

    /// `book.participants(of:).count` for an open circle without copying its participant set.
    static func participantCount(of circle: Circle, in book: CircleBook) -> Int {
        guard let joined = book.open[circle.id]?.participants else { return 1 }
        return joined.count + (joined.contains(circle.owner) ? 0 : 1)
    }
}

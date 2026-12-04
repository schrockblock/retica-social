import Foundation
import SocialKernel
import SocialStore

/// The people a record is for first, so a large circle seeds them before anyone picked by hash
/// (`Spread.seeds`' `interested`). Read from what this phone holds; a record it lacks names nobody.
public enum Interest {
    /// - `post`: my friends, in id order;
    /// - `comment`: the post's author, then the authors of earlier comments on that post, oldest
    ///   first;
    /// - `reaction`, `retract`: the target's author;
    /// - anything else: nobody.
    /// Never the record's own author; no duplicates.
    public static func of(_ record: RecordEnvelope, friends: Set<IdentityHash>,
                          store: RecordStore) async -> [IdentityHash] {
        var people: [IdentityHash] = []
        switch record.kind {
        case .post:
            people = friends.sorted()
        case .comment:
            guard let post = record.decode(CommentBody.self)?.body.post else { return [] }
            if let target = try? await store.record(post) { people.append(target.author) }
            let earlier = ((try? await store.records(record.scope)) ?? [])
                .filter { $0.kind == .comment && ($0.issuedAt, $0.id) < (record.issuedAt, record.id) }
                .filter { $0.decode(CommentBody.self)?.body.post == post }
            people += earlier.map(\.author)
        case .reaction:
            guard let target = record.decode(ReactionBody.self)?.body.target else { return [] }
            if let found = try? await store.record(target) { people.append(found.author) }
        case .retract:
            guard let target = record.decode(RetractBody.self)?.body.target else { return [] }
            if let found = try? await store.record(target) { people.append(found.author) }
        default:
            return []
        }
        var seen: Set<IdentityHash> = [record.author]
        return people.filter { seen.insert($0).inserted }
    }
}

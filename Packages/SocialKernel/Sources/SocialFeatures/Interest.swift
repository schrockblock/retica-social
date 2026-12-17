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
    /// - `rsvp`: the event's host (the post's author), when the post is held and in the answer's
    ///   scope;
    /// - `eventEdit`: when the post is held, by the edit's author and in its scope (else nobody):
    ///   everyone going to the event: per person their latest `rsvp` on the post in its scope (by
    ///   `issuedAt`, then id) is `going`; ordered by when they answered, then id;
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
        case .rsvp:
            guard let post = record.decode(RSVPBody.self)?.body.post,
                  let found = try? await store.record(post), found.scope == record.scope
            else { return [] }
            people.append(found.author)
        case .eventEdit:
            // Only the host's own edit, in the post's scope, counts in the fold; a forged one
            // goes to nobody first.
            guard let post = record.decode(EventEditBody.self)?.body.post,
                  let found = try? await store.record(post),
                  found.author == record.author, found.scope == record.scope
            else { return [] }
            var latest: [IdentityHash: (issuedAt: UInt64, id: RecordID, answer: RSVPBody.Answer)] = [:]
            for answer in (try? await store.records(record.scope)) ?? [] where answer.kind == .rsvp {
                guard let body = answer.decode(RSVPBody.self)?.body, body.post == post else { continue }
                if let current = latest[answer.author], (current.issuedAt, current.id) >= (answer.issuedAt, answer.id) {
                    continue
                }
                latest[answer.author] = (answer.issuedAt, answer.id, body.answer)
            }
            people = latest
                .filter { $0.value.answer == .going }
                .sorted { a, b in
                    a.value.issuedAt != b.value.issuedAt ? a.value.issuedAt < b.value.issuedAt : a.key < b.key
                }
                .map(\.key)
        default:
            return []
        }
        var seen: Set<IdentityHash> = [record.author]
        return people.filter { seen.insert($0).inserted }
    }
}

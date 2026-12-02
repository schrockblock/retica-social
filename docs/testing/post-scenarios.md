# Post scenarios

What the post scenarios cover, what they do not, and what they found. Method:
`ReTiCA/docs/testing-philosophy.md`. Tests: `Packages/SocialKernel/Tests/SocialFeaturesTests/PostScenarios.swift`.

## The promise

> What I post, and every comment and reaction on it, reaches exactly the post's audience, appears
> in their feeds in the order it was written, and leaves when I delete it or when a reader leaves
> the audience.

## The harness

`AppWorld` (see `friend-scenarios.md`): one real `AppFeature` store per phone over the real
in-memory store, an ephemeral signer, the in-memory fabric and one shared `TestClock`. Friendships
are made the way a person makes them (scan, Accept), never set directly. A phone posts through the
composer (audience menu, text, Post), comments, reacts and deletes through the open post, and opens
profiles from the Friends tab or a name in the feed. Assertions read the feed's items (text,
author, comments, reaction counts, order) and a profile's timeline.

### What the harness does not model

A pass says nothing about these.

- Real packet sizes on the wire and encryption; only `SyncPacket`'s inline size check is real. A
  "long" post is 1,200 characters, far past one packet.
- Link timing, path discovery, the hub's queue, APNs. Offline means off the fabric; the fabric holds
  packets both ways for an offline phone and flushes them in order on return, which the live client
  does only while the sender keeps running (no durable outbox).
- Clock skew between phones: every phone reads the same wall clock. Future-dated posts are covered
  by `FeedFoldTests`.
- Relaunch, and the views themselves.

## The matrix

Dimensions: audience (Friends, Public; groups are plan 6 and not wired yet); reader (the author's
friend, a friend of a friend, a stranger, a former friend); delivery (inline, too long so nudge and
pull, reader offline, author offline); what is done (post, comment, reaction, delete).

### Posts

| Audience | Reader | inline | long (pull) | reader offline | Test |
|---|---|---|---|---|---|
| Friends | friend | in feed at once | in feed after the pull | in feed on return, in time order | `aFriendsPostIsSeenByAFriendOnly`, `aLongPostArrivesByPull`, `postsMadeWhileAFriendIsOfflineAppearOnReturnInTimeOrder` |
| Friends | friend of a friend | never | none: a long post nudges only roster members, and a pull by a non-member is refused (`AudienceScenarios` covers the refusal) | none: as inline, nothing is queued for a non-member | `aFriendsPostIsSeenByAFriendOnly` |
| Friends | stranger | never | none: as above | none: as above | `aFriendsPostIsSeenByAFriendOnly` |
| Friends | former friend (after unfriend) | earlier posts leave the feed; new ones never arrive | none: new long posts are never nudged to them; their pull is refused (`FriendScenarios`) | none: nothing is queued for them | `afterUnfriendingTheirFriendsPostsLeaveMyFeedAndNewOnesNeverArrive` |
| Public | friend | in feed at once | none: Public delivery is the same fan-out as Friends (`Recipients.of`), so the long-post path is row 1's | none: as long | `aPublicPostIsSeenByAFriendAtOnceAndByAStrangerAfterOpeningTheProfile` |
| Public | friend of a friend (opens the profile from the friend's friends list) | on the profile after it opens (pull of the public log) | none: a public log pull returns long and short records alike | none | same test |
| Public | stranger who never opens the profile | never pushed | none | none | none: a public post is pushed to friends only (spec, "Known limits"); asserting absence adds nothing to the row above |

### Comments, reactions, delete

| What | By | Seen by | Not seen by | Test |
|---|---|---|---|---|
| comment on my Friends post | my friend B | my other friend C, and me | B's own friend D, who is not mine | `aFriendsCommentIsSeenByMyOtherFriendsOnly` |
| reaction on my Friends post | my friend B | my other friend C, and me | B's friend D | `aReactionIsSeenByTheSameAudience` |
| comment or reaction arriving before its post | | | | none here: `FeedFoldTests` covers the fold; the fabric delivers in order |
| delete (retract) my post | me | removed for every friend who had it, and for me | n/a | `aRetractRemovesThePostForEveryoneWhoHadIt` |
| retract by someone else | | | | none here: `FeedFoldTests` covers it (the fold ignores it) |

### Cost

| What | Bound | Test |
|---|---|---|
| one short Friends post, N friends (N = 1, 3, 5) | exactly N deliveries, no pulls | `costGuardOneShortFriendsPostIsNDeliveriesAndNoPulls` |

## Mutation runs (2026-12-01)

All mutations were in `AppFeature.swift`'s wiring and reverted afterwards; the suite was green
before and after.

| Mutation | Post scenarios that failed |
|---|---|
| Batch: Friends' `publish` not forwarded to Sync, readable scopes never shrink, comments routed nowhere, `friendsChanged` not sent to Sync | all 11 (the comment and reaction tests by their non-wrapped expectations) |
| Readable scopes never shrink, alone | `afterUnfriendingTheirFriendsPostsLeaveMyFeedAndNewOnesNeverArrive` |
| `friendsChanged` not sent to Sync, alone | `aPublicPostIsSeenByAFriendAtOnceAndByAStrangerAfterOpeningTheProfile` |
| Comments routed nowhere, alone | **none**: while known issue 1 stands, a friend's comment never leaves their phone anyway, so no scenario can tell a dropped route from a refused record. Once issue 1 is fixed, the wrapped expectations in `aFriendsCommentIsSeenByMyOtherFriendsOnly` cover this route. |

## Known issues

Wrapped with `withKnownIssue` in the tests, so each is counted in every run and the test reports it
when it stops failing.

1. **A friend's comment or reaction on my Friends post reaches no one.**
   `aFriendsCommentIsSeenByMyOtherFriendsOnly`, `aReactionIsSeenByTheSameAudience`: Bob comments
   on (or reacts to) Ada's Friends post; Bob sees his own comment, but Ada and Ada's other friends
   never do. Mechanism: comments and reactions are written in the post's scope (Ada's Friends
   circle), and `Authorization.mayWrite` allows only the owner to write to a `.friends` circle
   (`Authorization.swift`, `case .friends, .personal: return record.author == circle.owner`).
   `SyncFeature.publish` drops the record before storing or sending it, and every receiver would
   refuse it too. The author's own reactions and comments work. Checked against the real system:
   the live app runs the same `SyncFeature.publish` guard, so this affects real phones. Spec: "A
   comment or reaction is published in its post's scope, to that scope's recipients" and the
   Friends circle is "owner-only posting", so the rule needs a carve-out (for example: in a
   `.friends` or `.personal` circle, members may write `comment`, `reaction` and their own
   `retract`). Owner: `Authorization.swift`, currently being edited by the groups lane.

## Gaps

- Groups (plan 6) are not wired into `AppFeature` yet; no group row is run here.
- A stranger's Public posts, once pulled by opening their profile, also show in my feed
  (`FeedFeature.canRead` accepts every public log). The spec's feed lists only public logs of people
  I follow or am friends with. Recorded, not asserted either way.
- No relaunch, clock skew, or live-mesh run.

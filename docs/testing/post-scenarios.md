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
- The views themselves.

## The matrix

Dimensions: audience (Friends, Public; groups have their own file, `group-scenarios.md`); reader (the author's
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
| retract by someone else | | | | none here: `Authorization.mayWrite` lets a member write a `retract` in my Friends circle (to take back their own comment or reaction); whether it removes anything is the feed fold's rule, own records only, covered by `FeedFoldTests` |

### My own post after a restart (added 2026-12-15)

Dimension: whom I know when I post. Every row is run for a Friends and a Public post, with my own
comment and reaction on it, then a relaunch.

| Whom I know | Friends post | Public post | Test |
|---|---|---|---|
| nobody, ever | still there (was lost: see "Closed") | still there | `myPostIsStillThereAfterARestart` |
| nobody, one request unanswered | still there (was lost) | still there | same test |
| one friend | still there | still there | same test |
| nobody now, one friend unfriended | still there | still there | same test |
| one friend, and I post as the app opens, before my stored lists are read | reaches them, still there after a restart, and no second list is written; the same for a group post | none: a public log has no list to wait for | `aPostMadeAsTheAppOpensIsKeptAndReachesItsAudience` |
| nobody when I posted, then a first friend | reaches them after they refresh; a stranger never gets it | none: as `aPublicPostIsSeenByAFriendAtOnceAndByAStrangerAfterOpeningTheProfile` | `aFriendsPostMadeBeforeMyFirstFriendReachesThemOnceWeAreFriends` |

### Cost

| What | Bound | Test |
|---|---|---|
| three Friends posts with no friends, across a relaunch | nothing sent; one Friends list written | `costGuardFriendsPostsWithNoFriendsSendNothingAndWriteOneList` |
| one short Friends post, N friends (N = 1, 3, 5) | exactly N deliveries, no pulls | `costGuardOneShortFriendsPostIsNDeliveriesAndNoPulls` |

## Mutation runs (2026-12-01)

All mutations were in `AppFeature.swift`'s wiring and reverted afterwards; the suite was green
before and after.

| Mutation | Post scenarios that failed |
|---|---|
| Batch: Friends' `publish` not forwarded to Sync, readable scopes never shrink, comments routed nowhere, `friendsChanged` not sent to Sync | all 11 (the comment and reaction tests by their non-wrapped expectations) |
| Readable scopes never shrink, alone | `afterUnfriendingTheirFriendsPostsLeaveMyFeedAndNewOnesNeverArrive` |
| `friendsChanged` not sent to Sync, alone | `aPublicPostIsSeenByAFriendAtOnceAndByAStrangerAfterOpeningTheProfile` |
| Comments routed nowhere, alone | **none** before known issue 1 was fixed (a friend's comment never left their phone anyway). |
| 2026-12-01, groupwire batch: comments from the open post routed nowhere (`FeedFeature`), the member-answer rule reverted (`Authorization`), with four unrelated mutations | `aFriendsCommentIsSeenByMyOtherFriendsOnly`, `aReactionIsSeenByTheSameAudience` (plainly asserted now), and the `mayWrite` member rows in `AuthorizationTests` |

## Known issues

None open.

### Closed: a Friends post made with no friends vanished at the next launch (2026-12-15)

Seen on a phone: a post made in the morning was gone later, and the phone's database held only a
profile. `Authorization.mayWrite` refuses a record in a circle whose roster is unknown, and the
Friends roster was written only when the set of friends changed, so someone who never had a friend
had none. `SyncFeature.publish` dropped the post without a word while the feed, which merges what I
publish at once, went on showing it until the app restarted. `AppFeature.publish` now writes the
roster (`FriendsFeature.firstRoster`) before the first record in my Friends circle. Without the fix
the restart, first-friend and cost tests fail, and within `myPostIsStillThereAfterARestart` only the Friends cases of
the first two rows do.

The cost test then caught a fault in the first version of that fix: a post made before the stored
rosters were read at launch wrote a list of me alone, at the same revision as the real one. A record
for any circle now waits in `AppFeature.State.awaitingBook` until Sync's book is loaded. Before this
change such a post was refused in silence, whoever the author knew.

### Closed: a friend's comment or reaction on my Friends post reached no one (2026-12-01)

`aFriendsCommentIsSeenByMyOtherFriendsOnly`, `aReactionIsSeenByTheSameAudience`: Bob's comment and
reaction on Ada's Friends post were refused by `Authorization.mayWrite`, which let only the owner
write to a `.friends` or `.personal` circle, so `SyncFeature.publish` dropped them. The rule now is:
in a `friends` or `personal` circle the owner writes any kind; any current member writes `comment`,
`reaction` and `retract` (`Authorization.memberAnswerKinds`); `post` and `roster` stay owner-only;
`leave` as before. Whether a retract removes its target (its author's own records, same scope) stays
the feed fold's rule. `Recipients.of` sends a member's comment to the whole roster but the commenter,
the owner included (`SyncFeatureTests.aMembersCommentInAFriendsCircleGoesToEveryoneElseIncludingTheOwner`).
The `withKnownIssue` wrappers are gone; `AuthorizationTests` has member comment, reaction and
retract (accepted), member post and roster (refused) and non-member comment and reaction (refused)
rows for both friends and personal circles.

## Gaps

- Group posts are in `group-scenarios.md`.
- A stranger's Public posts, once pulled by opening their profile, also show in my feed
  (`FeedFeature.canRead` accepts every public log). The spec's feed lists only public logs of people
  I follow or am friends with. Recorded, not asserted either way.
- A record I publish that cannot be stored is still dropped in silence while the feed shows it:
  `SyncFeature.publish` returns without a word when the write is refused, and `store` ignores a
  database error (a full disk). Likewise, if the stored rosters cannot be read at launch, what waits
  for them is never stored. No test; the person is not told.
- Relaunch is covered for my own posts only. No clock skew or live-mesh run.

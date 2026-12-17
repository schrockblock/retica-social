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

### Answers to a Public post (added 2026-12-16)

Tests: `PublicAnswerScenarios`. Dimensions: who answers, how the answer travels, what is done.

| Who answers | short (inline) | long (nudge and pull) | Reaches | Test |
|---|---|---|---|---|
| a friend | yes | yes | me and my other friends at once, still there after a restart; not the answerer's own friends | `aFriendsAnswerReachesMeAndMyFriendsAndStays` |
| a stranger who opened my profile | yes | yes | me at once; anyone else when they next fetch my posts | `aStrangersAnswerReachesMeAndWhoeverFetchesMyPosts` |
| someone I blocked | hidden from me, and they are not told | none: same filter | n/a | `aBlockedPersonsAnswerIsNotShownToMe` |
| a friend, while I am offline | on my return | none: as online | me | `anAnswerMadeWhileIAmOfflineArrivesOnReturn` |
| me | none: my own public log, as my posts | none | my friends | `anAnswerInAPublicLogGoesToItsOwnerAndTheirFriendsNotMine` |

| What | Result | Test |
|---|---|---|
| comment, reaction | shown | the rows above |
| taking back a comment or reaction | gone for everyone who had it | `anAnswerTakenBackLeavesEverywhere` |
| a post in my name, or deleting my post | refused; my post stays | `nobodyElseCanPostInMyNameOrRemoveWhatIWrote` |
| any other kind | refused | `AuthorizationTests.mayWrite` |
| banner | a friend's, yes; a stranger's, none | `aFriendsAnswerHasABannerAndAStrangersHasNone` |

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
| one short answer to a Public post, N friends of its author (N = 1, 3, 5) | exactly N deliveries, no pulls | `costGuardOneShortAnswerIsOneDeliveryEachAndNoPulls` |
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

### Closed: a comment or reaction on someone else's Public post reached no one (2026-12-16)

Three faults, each enough alone. `Authorization.mayWrite` let only the owner write to a public log,
so the answer was refused and its author told it wasn't saved. `Recipients.of` would have sent it to
the answerer's friends, not to the post's author and theirs. `SyncFeature.nudgeIsPlausible` ignored a
nudge about a public log from anyone but its owner, so a long comment would never have been fetched.
Now anyone may write `comment`, `reaction` and `retract` there, and nothing else.

Checked against broken code: before the fix all the scenarios fail except
`nobodyElseCanPostInMyNameOrRemoveWhatIWrote`, the guard. With anyone allowed to write anything,
blocks ignored and answers also sent to the answerer's friends, that guard, the blocked test and the
friend's-answer test fail.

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
- What happens when a post cannot be stored is in `save-failure-scenarios.md`.
- Relaunch is covered for my own posts only. No clock skew or live-mesh run.
- Anyone who has my ID may answer my Public posts. I can block them; I cannot delete their comment
  for everyone, nor close a post to comments.
- My reply to a stranger under my Public post is sent to my friends only; the stranger sees it when
  they next open my profile.
- An answer needs its author's phone (or someone holding it) and mine to meet. I do not ask friends
  for answers I missed; the author's phone keeps trying to deliver.
- A phone with the version before this one still refuses other people's answers on Public posts.

# Block scenarios

What the blocking scenarios cover, what they do not, and what they found. Method:
`ReTiCA/docs/testing-philosophy.md`. Plan: `docs/superpowers/plans/2026-12-02-08-blocking.md`.
Tests: `Packages/SocialKernel/Tests/SocialFeaturesTests/BlockScenarios.swift` (whole phones),
`BlockingMeshTests.swift` (the decorator's rules one by one), `NotifySnapshotTests.blockedPeopleAreListedWithNoNameAndNoKey`
(the snapshot builder), `Tests/SocialStoreTests/BlockStoreTests.swift` (storage).

## The promise

> Once I block someone, I see nothing from them and send nothing to them, they are not told, and
> it stays that way after I quit the app, until I unblock them.

## How it is built (what the scenarios exercise)

- `BlockStore` (SocialStore, migration `2026-12-02 blocks`): the rows; newest first; a second block
  keeps the first date.
- `BlockedPeople`: the one lock-guarded set the mesh decorator reads. `AppFeature` fills it from the
  store at launch, before the records load and sync starts, and on every block and unblock.
- `MeshClient.blocking(_:)` (`SocialFeatures/BlockingMesh.swift`), the one network boundary:
  - `deliver`: blocked people are taken out of the recipients, except for the `unfriend` that ends our
    friendship and a `roster` that drops them;
  - `pull` from a blocked server throws (checked before the call and again when the reply comes);
  - `serve`: a blocked requester gets only what `deliver` would still send them (a roster that drops
    them, our unfriend), which for every other request is an empty reply;
  - `incoming`: nudges from a blocked sender and inline records by a blocked author are dropped,
    except `roster` and `leave` records; every other event (and any `MeshEvent` case added later) passes.
- Hiding (records by a blocked author that arrive from someone else are stored, not shown): the
  feed and group pages leave their posts, comments and reactions out of the fold; the friend book
  leaves our pair out (no request either way, no friendship); a group they own is never pending; the
  notification snapshot lists them in `blocked` and gives them no name and no key.
- Blocking a friend unfriends them first (the unfriend and my new Friends roster still reach them).

### Decisions made in this lane (the plan left them open or they were needed to keep its promise)

1. **What still reaches a blocked person.** The plan's guard counts "the unfriend and one roster"
   as sent, while `deliver` removes blocked people. `MeshClient.mayStillReach` lets exactly those
   through: an `unfriend` between us, and a `roster` that does not list them. Both tell them only
   what being cut off would (they cannot tell a block from an unfriend or a removal).
2. **Serving them that roster.** A roster is usually too big for one packet, so the person it drops
   gets a nudge and pulls it from me. With the plan's empty reply they never got it: a removed
   member kept the group, and an unfriended friend kept reading my Friends list as it was at the
   block (`aBlockedMemberStaysInMyGroupUntilIRemoveThemAndLearnsOfTheRemoval`,
   `aBlockedFriendIsUnfriendedAndNeitherGetsTheOthersNewPosts` failed). `serve` now filters the
   real reply through `mayStillReach` instead of answering empty. For any request other than the
   one for that roster or our direct log, the reply is still empty.
3. **Membership records from a blocked person.** The plan excepts `roster`; this lane also excepts
   `leave` (a blocked member who leaves a group I own must still be taken out), for inline records
   and for nudges alike.
4. **Pending friend requests.** "Cancels my outgoing request locally and drops their incoming one":
   while the block lasts the friend book leaves our pair out; nothing is sent. Unblocking folds the
   pair back in as it stands, so a request still pending shows again (theirs under Requests, mine
   under Sent). A friendship the block ended stays ended (the unfriend record is the latest).
5. **Opening a blocked person's profile pulls nothing**, from them or anyone else. Scanning a blocked
   person's code is refused ("You blocked …. Unblock them on their profile first.").
6. **A blocked person stays in a group's member list** (the owner needs the row to remove them);
   only their posts, comments and reactions are hidden.
7. **An unreadable block list loads as empty** at launch (nothing blocked) rather than stopping the
   app.

## The harness

`AppWorld` (see `friend-scenarios.md`): one real `AppFeature` store per phone over a real in-memory
SQLite `RecordStore`, the in-memory fabric and one shared `TestClock`. For this lane each phone's
mesh client is wrapped with the shipped `MeshClient.blocking` decorator around a `BlockedPeople`
made fresh at each launch, and each phone has a real in-memory `BlockStore` kept across `relaunch`,
exactly as `AppRuntime` wires the app. Block and Unblock are driven as the screens send them: a
presented profile's menu (`blockTapped`, then the confirmation's `block`), the blocked profile's
Unblock, and Me > Blocked people > Unblock.

### What the harness does not model

A pass says nothing about these.

- The live mesh, push hub and APNs. Pushed packets reach the app through `MeshClient.injectPushed`
  and come out of `incoming`, so the decorator sees them too; that path is read, not run. The
  notification extension's decision is checked by running `NotifyJudge` on real records against the
  snapshot the app wrote, not by a pushed packet.
- The extension's snapshot file being stale: a block takes effect for banners only after the app has
  written the new snapshot (`AppFeature.writeSnapshot`, on the block action itself).
- A real Link's `requester`: the fabric always identifies the puller. An unidentified pull (`nil`)
  cannot be recognised as the blocked person and is served as anyone else (public logs only).
- A blocked person using a new identity: nothing here can see that.
- The SwiftUI views (`ProfileView`'s menu and blocked screen, `BlockedView`, the Me tab row) are
  compiled for the iOS Simulator but not run.
- Relaunch is of the app's state only; the block list's file persistence is `BlockStoreTests.aBlockSurvivesReopeningTheDatabase`.

## The matrix

Ada blocks Bob. Cal (or Eve, a fresh stranger) is the other side of the boundary: the same event
from them still gets through. Rows: who Bob is to Ada. In `groupOwner` and `groupMember` the owner
unfriended the other after the group was made, so the row is about the group alone.

Columns (after the block): A his new post, B his comment on my post, C his reaction, D his friend
request, E his nudge, F his pull from me, G my new post's recipients, H a group he adds me to,
I a roster change by him as owner, J the banner decision, K after unblock. "Test" names are in
`BlockScenarios` unless prefixed.

### stranger, requester, requested

| Col | Expected | Test |
|---|---|---|
| A, B, C, E, G | none: we share no scope. Public posts go to friends only and circles to members (`Recipients.of`), so nothing of his is addressed to me or mine to him, before the block or after. The two ways in are D and F. | none |
| D | his request never shows (for `requester`, his earlier one leaves at once); Eve's does; for `requested` his answer (an accept) does not make us friends | `aBlockedPersonsFriendRequestNeverShowsAndAnothersDoes` |
| F | his pull of my public log reaches me and is answered with nothing; Cal's is answered | `myServeRefusesABlockedPersonAndStillServesOthers` |
| H | none: only a friend can add me to a group (`GroupsFeature.notFriendMessage`) | none |
| I | none: he owns no circle I am in | none |
| J | no banner for his request, no name, no key; Cal's request bannered | `aBlockedPersonGetsNoBannerNameOrKeyAndOthersStillDo` |
| K | `stranger`: an ordinary profile (Add Friend); `requester`: his request shows again (Accept); `requested`: my request shows under Sent again | `unblockingShowsWhatWasHiddenButRestoresNoFriendship` |

### friend

| Col | Expected | Test |
|---|---|---|
| A | we are unfriended (he is told, as by any unfriend); his new Friends and public posts never reach me; mine never reach him; Cal still gets mine | `aBlockedFriendIsUnfriendedAndNeitherGetsTheOthersNewPosts` |
| B, C | his comment and reaction on my older Friends post are not shown; Cal's are. His app no longer shows him that post (my Friends circle left his feed with the unfriend), so the records are signed and handed to his sync layer as his app would; his own app now refuses them (he holds the roster that dropped him), and mine would drop and refuse them | `aBlockedFriendsCommentAndReactionOnMyOlderPostAreHidden` |
| D | as above | `aBlockedPersonsFriendRequestNeverShowsAndAnothersDoes` |
| E | none here: his posts no longer go to me at all after the unfriend; the nudge rule is the group rows' column E | none |
| F | as above; and he can no longer read my friends list (he pulled the roster that dropped him) | `myServeRefusesABlockedPersonAndStillServesOthers`, `aBlockedFriendIsUnfriendedAndNeitherGetsTheOthersNewPosts` |
| G | he is not a recipient of my Friends or public posts | `aBlockedFriendIsUnfriendedAndNeitherGetsTheOthersNewPosts` |
| H | a pending group of his leaves my Groups tab at once; one he makes while he has not heard of the block (offline) never shows; Cal sees both; unblocking shows the earlier one again at once | `aGroupABlockedPersonAddsMeToIsNeverPending` |
| I | none: his Friends roster after the unfriend drops me, which only removes his friends list from my view | none |
| J | as above | `aBlockedPersonGetsNoBannerNameOrKeyAndOthersStillDo` |
| K | not friends; an ordinary profile with Add Friend | `unblockingShowsWhatWasHiddenButRestoresNoFriendship` |

### coMember, groupOwner, groupMember (a group we are both in)

| Col | Expected | Test |
|---|---|---|
| A | his group post is not in my feed or on the group page, also after it is fetched from Cal (then stored, still hidden); Cal's is | `aBlockedCoMembersGroupPostsAreHiddenAndOtherMembersShow` |
| B, C | his comment and reaction on my group post are hidden, also after a fetch from Cal; Cal's show; Cal sees both | `aBlockedCoMembersCommentAndReactionOnMyPostAreHiddenAndOthersShow` |
| D | as above | `aBlockedPersonsFriendRequestNeverShowsAndAnothersDoes` |
| E | his long post's nudge costs me no pull; Cal's long post is pulled and shown | `aBlockedCoMembersNudgeCostsMeNoPullAndAnothersIsPulled` |
| F | as above | `myServeRefusesABlockedPersonAndStillServesOthers` |
| G | my group post is not sent to him (no packet); Cal gets it | `myNewGroupPostIsNotSentToABlockedCoMemberAndIsToOthers` |
| H | none: in `coMember` and `groupMember` he does not own the group; in `groupOwner` he already owns my accepted group and he unfriended me, so he cannot add me to another | none |
| I | `groupOwner`: his rename and his removal of me still apply (via Cal, since a pull from him throws); in a group of two they do not: **known issue 1**. `groupMember`: he stays a member until I remove him, and my removal reaches him; his leave is still answered and Cal sees him gone. `coMember`: none, Cal owns it | `aBlockedOwnersRenameAndRemovalStillApply`, `aBlockedOwnersRenameOfATwoPersonGroupStillApplies` (known issue), `aBlockedMemberStaysInMyGroupUntilIRemoveThemAndLearnsOfTheRemoval`, `aBlockedMemberWhoLeavesMyGroupIsStillTakenOut` |
| J | as above (his key was in the snapshot before, in `groupOwner` and `groupMember`) | `aBlockedPersonGetsNoBannerNameOrKeyAndOthersStillDo` |
| K | an ordinary profile; his next group post shows | `unblockingShowsWhatWasHiddenButRestoresNoFriendship` |

### Across rows

| What | Expected | Test |
|---|---|---|
| his posts and comments already in my feed and on an open group page | gone at once (no network step); back at once on unblock | `aBlockedPersonsOldPostsAndCommentsLeaveAtOnceAndReturnOnUnblock` |
| his profile | only his name, "You blocked this person" and Unblock; no timeline, no friends list; Add Friend sends nothing; reopening it pulls nothing; Unblock restores it | `aBlockedProfileShowsOnlyTheNameAndUnblock` |
| Me > Blocked people | newest first; Unblock per row; empty state; rows leave the store | `theBlockedPeopleListIsNewestFirstAndUnblocksFromEachRow` |
| blocking myself | no menu on my own profile; a block of me changes nothing | `iCannotBlockMyself` |
| scanning a blocked person's code | refused, nothing sent | `scanningABlockedPersonsCodeIsRefusedAndSendsNothing` |
| relaunch | the list, the snapshot and the decorator all still block (his new post is dropped on arrival, Cal's shows) | `aBlockSurvivesARelaunch`; storage: `BlockStoreTests.aBlockSurvivesReopeningTheDatabase` |
| block while a pull from him is in flight | opening his profile and blocking in the same moment stores nothing from that pull; a reply already on the wire is dropped | `blockingRightAfterOpeningTheirProfileStoresNothingFromThatPull`; `BlockingMeshTests.aReplyArrivingAfterTheBlockIsDropped` |
| the decorator's rules one by one | deliver, the two exceptions, pull before and after, serve, incoming (drop, membership exception, relayed records, malformed bytes, other events), nothing blocked passes all | `BlockingMeshTests` |
| the snapshot builder | blocked listed; no name or key for a blocked friend, co-member or requester | `NotifySnapshotTests.blockedPeopleAreListedWithNoNameAndNoKey` |

### Cost

| What | Bound | Test |
|---|---|---|
| blocking, every row | `friend`: exactly 2 packets to Bob (unfriend, roster) and 1 to Cal (roster); every other row: 0 packets to anyone; no pull in any row | `costGuardBlockingSendsAtMostTheUnfriendAndOneRoster` |
| a blocked co-member's nudge | no pull | `aBlockedCoMembersNudgeCostsMeNoPullAndAnothersIsPulled` |
| opening a blocked profile | no pull | `aBlockedProfileShowsOnlyTheNameAndUnblock` |

## What blocking cannot do

Each is asserted, so the claim is checked rather than assumed.

| Limit | Test |
|---|---|
| Other members of a shared group may still serve my group posts to the blocked person (here: I am offline, he refreshes, Cal serves him my post) | `cannotDoAnotherMemberMayServeMyGroupPostsToABlockedMember` |
| My Public posts stay public: a friend of mine may serve them to him (I serve him nothing; when I am unreachable his pull falls back to his friends, and Cal serves my public post) | `cannotDoAFriendOfMineMayServeMyPublicPostsToABlockedPerson` |
| He keeps whatever he already holds | `cannotDoABlockedPersonKeepsWhatTheyAlreadyHold` |

Also: he can tell he was unfriended or removed (the same records as without a block), and he can
keep sending; his packets still reach my phone and are dropped there (no traffic is saved upstream).

## Mutation runs (2026-12-02)

Batch 1 (one run, reverted after): deliver unfiltered; pull guards removed; serve unfiltered;
incoming drops only membership records (the exception inverted); feed and group-page filters off;
friend book ignores blocks; scan refusal off; pending filter off; snapshot `blocked: []`; block
does not unfriend; block removes the person from groups I own; unblock keeps the row; launch loads
no blocks; profile never blocked; profile menu offered on my own profile and the self-guard off;
profile pulls for blocked people. Every new test failed except:

- `cannotDoABlockedPersonKeepsWhatTheyAlreadyHold`: it asserts a limit on another phone; no change
  in this lane's code can reach into Bob's store.
- `BlockingMeshTests.nothingBlockedPassesEverything` and the `BlockStoreTests` (the batch's store
  mutation was a no-op by a parsing slip): batch 2 (block store `block` does nothing; decorator
  drops every event) failed all four `BlockStoreTests` and `nothingBlockedPassesEverything`.
- `costGuardBlockingSendsAtMostTheUnfriendAndOneRoster` failed for `friend` and `groupMember` only.
  The zero rows for `stranger`, `requester`, `requested`, `coMember` and `groupOwner` have no code
  path at block time that sends; they are kept as a guard against one being added.

## Known issues

1. **A blocked owner's roster changes do not reach me in a group whose only other reachable member
   is that owner.** A group roster is usually a nudge; I pull it from the sender, and a pull from a
   blocked server throws (plan decision 2). In larger groups the pull falls back to another member.
   Test: `aBlockedOwnersRenameOfATwoPersonGroupStillApplies` (wrapped). Owner to decide: allow a pull
   from a blocked server that keeps only membership records, or accept the limit. (A removal from a
   two-person group lists one member, fits a packet and does arrive.)

## Gaps

- Pushed packets through the decorator are read, not run (see the harness limits).
- Outbox lane interaction (read, not run): rows owed to a blocked recipient stay until they expire,
  since `deliver` drops them and a blocked requester's `have` list never reaches the responder's
  settling logic. They cost nothing on the wire.
- `peerReachable` from a blocked peer still makes the sync layer try a pull from them (it throws at
  once, retries twice, then may ask another member); bounded, local, not measured.
- I cannot add a blocked person to a group: only friends can be added, and blocking ends the
  friendship. Read, not run.
- `PostDetailFeature` needed no change: it shows the feed's item, which the fold already filters (an
  open post by a blocked author closes on the refold). There is no "liked by" list today; reaction
  counts leave out blocked people.

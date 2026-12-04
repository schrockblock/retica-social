# Public group scenarios

What the public-group scenarios cover, what they do not, and what they found. Method:
`ReTiCA/docs/testing-philosophy.md`. Plan: `docs/superpowers/plans/2026-12-02-10-public-groups.md`,
Task 8. Spec: `docs/superpowers/specs/2026-12-02-large-groups-design.md`, "Decisions (2026-12-02)".
Tests: `Packages/SocialKernel/Tests/SocialFeaturesTests/PublicGroupScenarios.swift` (whole phones over
`AppWorld`). The rules one at a time are in `OpenMembershipTests`, `AuthorizationTests`,
`SpreadSyncTests`, `CatchUpTests`, `GroupsFeatureTests`, `GroupDetailFeatureTests`,
`ProfileFeatureTests`, `NotifyJudgeTests` and `NotifySnapshotTests`.

## The promise

> Anyone can find a public group through a person's profile, an invitation or a code, join it, and
> from then on see what its members post and be seen by them, however many there are, with no phone
> sending more than its share; someone removed from it vanishes from it everywhere and stays out
> until restored.

## The harness

`AppWorld`, as for the other scenario files (see `friend-scenarios.md`): one real `AppFeature` store
per phone over a real in-memory SQLite `RecordStore`, outbox, block list and member paging store,
the in-memory fabric, one shared `TestClock` and wall clock. Phones are driven only through what
their screens send: New group with "Public group" on; a profile opened by tapping a name (in a
comment, a member list, or the presented-profile route the feed uses); Join on a profile's card;
Invite friends, Share code, Remove from group, Restore, Make / Remove as moderator in the member
list; Join and Decline on an invitation; Friends > Scan for a code. Records signed by hand appear
only where no screen offers the action (a banned person's next post, a plain member's ban, a join
to a private or deleted group).

Added for this file:

- `AppWorld(limits:)`: every phone reads these spread limits. The scenarios use
  `shrunkSpreadLimits()`: large above **4** participants, **2** seeds, **2** membership seeds,
  forward **1** (charter and ban forward stays 3). A row that changes another number says so.
- `advance(minutes:)` lets virtual time pass in 5-second steps, so the 5-minute reconcile timer runs.
- `sleep()` / `wake()`: off the air with the hub holding packets (`heldForRecipient`), then back.
- `InMemoryFabric.sent(of:from:)`: every packet a phone transmitted for a record, including those
  the hub held for a sleeper (the old `packets(of:from:)` counted only packets handed over live, so a
  budget guard over sleepers would have been vacuous).
- `InMemoryFabric.refusePulls(to:when:)`: a server that stops answering chosen pulls (member pages).
- A phone relaunched while asleep now stays asleep and the hub keeps what it held for it. Before,
  re-registering brought the phone back on the air with an empty inbox, which no real hub does.

### What the harness does not model

A pass says nothing about these.

- Real hub timing, APNs and the notification extension: banners are judged by running `NotifyJudge`
  on the real record against the snapshot the app wrote.
- Radio loss, path discovery and Link timing (an online phone always has a path; a pull to an online
  phone always answers unless `refusePulls` says otherwise).
- More than a dozen phones. Every size above that is the simulation's
  (`docs/testing/spread-limits.md`), which models sessions and spreading but not this code.
- The live client without a hub (`lostUnlessResent`): no public-group scenario runs in that mode.
- Clock skew between phones; the SwiftUI views.
- Which phones a seed or forward picks depends on random identities, so the phones that hold a
  record before reconciling differ from run to run. Scenarios assert what must hold whatever the
  draw (and compute the draw with the real `Spread` functions where it matters).

## The matrix

Rows are behaviours a person can state in one sentence; columns are the side of each boundary the
row runs on. "Size" is participants against the shrunk limit of 4: "small" is at most 4 (everyone is
sent everything), "large" is 5 or more (seeded, forwarded, reconciled).

| # | Scenario | Size | Found via | Who acts | State of the others | Relaunch | Order / special |
|---|---|---|---|---|---|---|---|
| 1 | `aFriendJoinsFromMyProfileAndWeSeeEachOthersPosts` | small | friend's profile | member | awake | no | |
| 2 | `aStrangerJoinsThroughAMembersProfileAndTheOwnerSeesTheirPost` (comment thread; member list) | small | stranger's profile | non-member | awake | no | card fetched by pulling the public log |
| 3 | `anInvitedFriendJoins` | small | invitation | member invites | awake | no | |
| 4 | `aDeclinedInvitationLeavesNoTraceForTheSender` | small | invitation | invitee declines | awake | after | |
| 5 | `aScannedCodeJoins` | small | code | stranger | awake | no | paging finished: count without "known" |
| 6 | `joinWhileTheInviterIsAsleepCompletesWhenTheyWake` (no relaunch; relaunch) | small | invitation | joiner | via asleep | both | |
| 7 | `leavingRemovesTheGroupFromMyProfileOnAFriendsPhone` | small | owner's profile | member leaves | awake | no | |
| 8 | `aBannedMembersPostsVanishForEveryoneAndTheirNextPostIsRefused` | small | owner's profile | owner bans | awake | no | banned person's page was open |
| 9 | `restoreBringsThemBack` (3; 6 participants) | small, large | owner's profile | owner restores | awake | no | |
| 10 | `aBanFromAPlainMemberChangesNothingOnAnyPhone` | small | owner's profile | plain member | awake | no | |
| 11 | `aBanArrivingBeforeTheCharterThatMakesItsAuthorModeratorTakesEffectWhenItArrives` | small | owner's profile | moderator | observer and owner asleep | no | ban before its charter |
| 12 | `aModeratorDemotedAfterBanningBringsTheMemberBackOnEveryPhone` | small | owner's profile | owner demotes, re-promotes | awake | no | ban voided, then revived |
| 13 | `aPrivateGroupCannotBeJoinedWithASelfSignedJoin` | small | none (hand-signed join) | non-member | awake | no | private group |
| 14 | `aDeletedPublicGroupRefusesNewJoins` | small | old invitation | non-member | awake | no | deleted group; **known issue** |
| 15 | `aPostReachesEveryoneAndTheAuthorSendsAtMostItsSeeds` (4; 5 participants) | small, large | owner's profile | author | awake | no | threshold n and n + 1 |
| 16 | `twelvePhonesHalfAsleepAllHaveThePostAfterTheyWakeAndReconcile` (wake after 30 s; 180 s) | large (12) | owner's profile | author | half asleep | no | either side of the outbox's 2-minute retry gap |
| 17 | guard `inThatRunNoPhoneSentMoreThanItsBudget` (30 s; 180 s) | large (12) | | | half asleep | no | author at most 2, others at most 1, sleepers counted |
| 18 | `aLongPostThatOnlyFitsANudgeReachesASleeperThroughAThirdPhone` | large (6) | owner's profile | author then asleep | one asleep | no | nudge, not inline |
| 19 | `aPostArrivingBeforeItsAuthorsJoinShowsOnceTheJoinIsFetched` | large (6) | owner's profile | newcomer | awake | no | post before its author's join; reconcile off |
| 20 | `aBlockedMembersPostsAreHiddenAndNothingIsSentToThem` | small | owner's profile | blocker | awake | no | |
| 21 | `aFriendsPostInALargeGroupBannersAndAStrangersDoesNot` | large (5) | owner's profile | friend; stranger | awake | no | banner through `NotifyJudge` |
| 22 | `privateGroupsBehaveExactlyAsBefore` | private group of 6 | | owner | awake | no | above the public limit, still everyone |
| 23 | `theMemberCountSaysKnownUntilPagingFinishes` | large (6) | owner's profile | joiner | owner drops off for pages | after | member page size 2 |
| 24 | `aJoinArrivingWhileTheOwnerRelaunchesStillGetsTheOwnersNextPost` | small | member's profile | joiner | owner asleep, wakes as it relaunches | during | join during the launch load |

24 tests, 31 cases (with their arguments).

### Each boundary, both sides

| Boundary | One side | Other side |
|---|---|---|
| Size (4 / 5 participants) | 1–8, 10–14, 15(4), 20, 24 | 9(6), 15(5), 16–19, 21, 23 |
| Who I learn of it from | friend: 1, 3, 6 | stranger: 2, 5, and every other row's setup (joiners are strangers to the owner) |
| Route in | profile: 1, 2, 7–12, 15–24 | invitation: 3, 4, 6, 14; code: 5 |
| Phone that serves the join | awake: 1–5 | asleep, then awake: 6 |
| Joiner relaunches while joining | no: 6 | yes: 6 |
| Who removes | owner: 8, 9 | moderator: 11, 12; plain member (refused): 10 |
| Ban state | banned: 8 | restored: 9; voided by demotion and revived: 12 |
| Ban and charter order | charter first: 8–12 | ban first: 11 |
| Post and join order | join first: everywhere else | post first: 19 |
| Join and launch | after the load: everywhere else | during the load: 24 |
| Recipient awake / asleep | awake: most | asleep: 11, 16, 18 |
| Sleeper wakes before / after the 2-minute retry gap | 16, 17 (30 s) | 16, 17 (180 s) |
| Inline / nudge | inline: most | nudge: 18 |
| Public / private | public: all but 13, 22 | private: 13, 22 |
| Live / deleted | live: all but 14 | deleted: 14 |
| Member paging | finished: 5 | unfinished, then finished after a relaunch: 23 |
| Banner judge | friend in a large group: 21 | stranger in a large group: 21 |

### Cells with no scenario ("none"), and why

- **Large × invitation or code:** none. The route in only decides whom the join pulls the group
  from; the pull reply is the same whatever the size, and size changes only spreading afterwards,
  which rows 15–19 cover.
- **Large × ban before its charter (row 11 at 5+):** none. Charters and bans forward to 3 and are
  in every reconcile reply; row 11's mechanism (a ban refused, then served again in the pull that
  brings the charter) does not depend on size.
- **Small-group banners:** none here; `NotifyJudgeTests.aSmallPublicGroupNotifiesEveryone` covers
  the rule, and the snapshot builder's size cut is covered by row 21 and `NotifySnapshotTests`.
- **Invitee asleep when the invitation is sent:** none here. An `invite` is a direct-scope record,
  delivered and retried as the direct kinds in `outbox-scenarios.md` are.
- **`lostUnlessResent` (no hub):** none. See the gaps.
- **A group that is large at launch (timer started by `bookLoaded`):** none as a person-visible row;
  the timer start on reconnecting is rows 16 and 18, and on growing while running is rows 15 and 16.
- **A `leave` or `ban` arriving during the launch load (row 24's mechanism):** none as a scenario.
  The same fix files them. Not run; read only: before the fix a left person would keep being sent
  the group's posts, and a banned person's later posts would be stored but hidden, neither of which a
  person sees.

## What the scenarios found

Every finding was first shown by its scenario failing for the reason given, then fixed (or recorded)
with the scenario unchanged.

| # | What a person saw | Cause | Scenario | Fixed in |
|---|---|---|---|---|
| F1 | In a group that grew past the large limit while the app ran, members who never went offline never received posts that missed them (2 of 4 in a group of 5; 2 of the 5 that stayed awake in a group of 12). | The reconcile timer started only from a reconcile that found a large group, which happens at launch and on reconnecting; nothing started it when a group became large later. The simulation in `spread-limits.md` assumes every member reconciles every 5 minutes. | 15 (5), 16 | `AppFeature`: on `SyncFeature`'s `membershipChanged` for a large public group I am in, with the timer stopped, send `.reconcile`. |
| F2 | A restored member never learned they were restored: the group stayed gone from their Groups tab and their next post went nowhere. The same for a member whose ban was voided by demoting its author. | `Recipients.of` sends a circle's record to its participants before the record applies; a banned person is not one, so neither the lifted ban nor the demoting charter reached them. | 9, 12 | `SyncFeature.swift` `Recipients.of`: a charter or ban in a public group also goes to everyone it lets back in, and a ban to the person it names; in a large group they are seeded first. |
| F3 | The owner who demoted a moderator still had the member that moderator removed hidden in their own feed (everyone else saw them again). | `GroupsFeature` reported changed bans to the feed after a ban or after records arrived, not after the owner's own charter. | 12 | `GroupsFeature.publishRoster` sends `bansChanged` when the new charter changes the standing bans. |
| F4 | A join that arrived while the owner's app was still loading at launch never counted on the owner's phone for sending: the owner's next post did not reach the new member (the group page did list them). Loose end (b): a person notices. | Records for a circle not yet loaded are held; when the load finished they were filed and stored but a filed `join`, `leave` or `ban` was never applied to the sync layer's own book, while `GroupsFeature` (which had loaded the store first) applied it. | 24 | `SyncFeature.fileHeld` files held membership records first, in issue order, applying each to the book. |
| F5 | The group page never said "N members known" while the member list was still being paged. Loose end (a). | `GroupDetailFeature.State.memberPagingDone` was never set. | 23 (and 5 for the other side) | `SyncFeature.State.pagingUnfinished` (set when paging starts, cleared when a page says it is the last; `pagingStopped` now carries `done`); `AppFeature` copies it to the open group page. |
| F6 | (Developer-visible only.) When a member was removed while their own group page was open, TCA reported an action sent to a page that had just closed. | `GroupsFeature.recordsStored` queued the page's `recordsStored` before `refresh` closed the page. | 8 | The page's records are handed down after `refresh`, only if the page is still open. |

Loose end (c) (two folds of membership, `SyncFeature`'s and `GroupsFeature`'s): F3 and F4 are the two
places they disagreed; rows 11, 12 and 24 now assert the page and the sync layer agree. Loose end
(d) (a stranger finds the card by pulling the public log): row 2, both routes, passed as built.

### Known issues (recorded with `withKnownIssue`, counted in every run)

1. **A join to a deleted public group waits for ever** (row 14). Cal was invited before Ada deleted
   the group. Join pulls the group from Ada, whose reply is empty: a dissolved circle is readable by
   no one (`Authorization.mayRead`), and the dissolving charter is served only to people a roster of
   it listed (`SyncFeature.reply`, `mayReadRemoval`), which for a public group is the moderators. Cal
   never learns the group is gone and the Groups tab shows "Joining…" until the app is reinstalled.
   The same happens for a pointer to a private group (a member leaked its nonce): the reply is empty
   and the join waits for ever. Not fixed: it needs a decision on how a non-member learns a group is
   gone (serve the final charter of a dissolved public group to anyone, or give a join that gets an
   empty answer a way to end).

## Three-step verification

(a) All 24 pass (31 cases), with the one known issue.

(b) One batch of 26 mutations, applied together, then reverted; every test failed:

- Task 2: banned authors may write (`mayWriteOpen`); a ban by any participant is accepted; a join in
  a private group is accepted; a join to a deleted group is accepted; only the owner's bans count
  (`OpenMembership`).
- Task 3: content in a large public group is sent to everyone (seeds ignored); membership records
  are seeded even in a small group; a private group above the limit is seeded; forwarding disabled;
  a post from an unknown author is not held (`waitsForJoin` returns nil).
- Task 4 / F5: paging never marks a group unfinished.
- Task 5: a join resolves before the charter arrives (`resolveJoining` ignores whether the charter is
  here); leaving does not retract my card; the card button never says "Joined"; blocked authors'
  posts are not hidden on a group page.
- Task 6: Invite sends nothing; Decline marks nothing; a scanned group code is ignored; joining marks
  are not saved.
- Task 7: every post in a large group banners.
- The fixes undone: F1 (no timer start), F2 (restored people not added to recipients), F3 (no
  `bansChanged`), F4 (held membership not applied), F6 (page records before `refresh`).
- Routes: tapping an author in a post, and a member in a member list, open nothing.

Batch result: 24 of 24 tests failed (247 issues). The first batch left
`inThatRunNoPhoneSentMoreThanItsBudget` passing: with membership records seeded even in small groups
the owner knew too few members for the group to be large, so the guard measured nothing. The guard
now also asserts the author knew all 12 participants and that the post went out; with that it fails
in the batch. Because the batch masks, its budget clause was also run against "seeds ignored" alone:
it fails (the author sent 11 packets).

(c) Reverted; the whole package suite passes (see the report for counts).

## Gaps that remain

- **Nothing here has run on two real devices.** The live mesh, the hub, APNs, Link timing and the
  notification extension are read, not run, for every row.
- **Sizes.** Above a dozen phones only the simulation speaks (`spread-limits.md`): no size up to
  100,000 misses 90% at second look; holding every `join` first breaks at about 107,000 members
  (50 MB at 466 bytes a join; 46.6 MB at 100,000). The quiet group of 100 is the weakest case (78.8%
  at first look). The simulation assumed every member reconciles every 5 minutes, which the code did
  not do before F1.
- **Known issue 1** above (joining a deleted or private group waits for ever).
- **A restored member's profile card is not republished.** Being banned retracts my card; being
  restored (or having the ban voided) does not put it back, so my profile no longer lists a group I
  am in again. Not asserted; the spec does not say.
- **Member paging resumes only at launch.** A server that drops off mid-list leaves the count saying
  "known" until the next launch (row 23); reaching another member does not resume it.
- **Paging and "known" in a group joined through someone who is not the owner** is not a separate
  row (paging has the same code path whoever serves it).
- **The sync lane's variant of F4** (a roster of the same revision and a membership record both
  arriving during the launch load, so `bookLoaded` keeps the loaded book and drops the record's
  effect) is not covered and not fixed. It needs a retransmitted charter to land in the few
  milliseconds of the load (an outbox retry waits at least 10 s after reachability), so it is judged
  unlikely; it would self-heal at the next change to that group.
- **No public-group scenario runs without a hub** (`lostUnlessResent`). Small public groups then rely
  on catch-up when a member is next reachable; large ones on reconciling.
- **Outbox retries and the budget.** At most 2 packets for the author held in row 17 with sleepers
  waking either side of the 2-minute retry gap (which path settled each sleeping seed's outbox row
  was not traced). A seed that stays unreachable for days is retried up to 8 times
  (`Outbox.maxAttempts`), beyond the spread budget, as for every other record; no row covers that.
- **Who gets forwarded what is random per run** (identities are random); rows 15 and 16 assert
  what must hold for any draw, and row 15 retries the post (up to 4 times) until a forward reaches
  someone who was not a seed, so forwarding is seen to work.

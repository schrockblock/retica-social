# Group scenarios

What the group scenarios cover, what they do not, and what they found. Method:
`ReTiCA/docs/testing-philosophy.md`. Tests: `Packages/SocialKernel/Tests/SocialFeaturesTests/GroupScenarios.swift`.

## The promise

> Everyone in a group, and nobody else, sees what is posted in it, from the moment they accept until
> they leave or are removed; only the person who made the group changes who is in it.

## The harness

`AppWorld` (see `friend-scenarios.md`): one real `AppFeature` store per phone (Sync, Feed, Friends,
Groups, profiles, wired as shipped) over a real in-memory SQLite `RecordStore`, an ephemeral signer,
the in-memory fabric and one shared `TestClock`. Each phone also has its own in-memory
`GroupAcceptances` (the local Accept list) and a random `uuid` (a group id's nonce).

A phone is driven through the actions its screens send: Groups tab > New group (name, friends
ticked, Create); the pending line's Accept and Decline; a group page's composer; the member list's
Add, Remove, Rename, Delete, Leave and a member row; the feed composer's audience menu; an open
post's comment field and reactions. Assertions read the Groups tab (groups and pending lines), a
group's member list and revision, a group page's posts, the feed (items and badges), the composer's
audience menu, and a presented profile.

`AppPhone.relaunch()` replaces a phone's store with a new one over the same record store, identity
and Accept list, re-registered on the fabric: a relaunch, as far as the app's state goes.

### What the harness does not model

A pass says nothing about these.

- The live mesh: paths, announces, encryption, Link timing. Only `SyncPacket`'s inline/nudge size
  check is real. Note that a group roster (nonce, name, every member) is usually too large for one
  packet, so roster changes travel as nudges and are pulled; the scenarios exercise that path.
- An offline phone's queue: the fabric holds packets both ways and flushes them in order. The live
  client keeps 4 per destination in memory (`MeshRoot`), lost on relaunch.
- Out-of-order delivery: the fabric delivers in order, so the out-of-order roster scenario hands the
  records to the receiver's sync layer itself (the wire is the edge being faked).
- The push hub, APNs and the notification extension.
- Clock skew: every phone reads one wall clock. The replayed-leave fix compares `issuedAt` values
  written by two phones (the leaver's leave, the owner's roster).
- The relaunch is of the app's state only: the old store is abandoned, not torn down.
- The SwiftUI views (a member list of 64 scrolling and staying tappable is not shown here).

## The matrix

Dimensions: who reads (member, non-member who is a friend of the owner, member who is not a friend
of the poster, member added later, removed member, member who left, member who has not accepted);
delivery (inline, long so nudge and pull, reader offline, owner offline); membership change (add,
remove, leave, rename, delete, forged roster, out-of-order rosters, a replayed leave).

### Who sees a group post

| Reader | inline | long (pull) | Test |
|---|---|---|---|
| member (accepted) | in feed, badge "Hill Street", on the group page | same, after the pull | `aMemberSeesAGroupPostWithTheGroupsBadgeAndANonMemberDoesNot` |
| non-member (the owner's friend) | never stored | never stored | same test |
| member who is not the poster's friend | in feed | none: as row 1 (the pull is served by any member) | `twoMembersWhoAreNotFriendsSeeEachOthersGroupPostsButNotTheirFriendsPosts` (and the poster's Friends post is not stored) |
| member added later, owner online | earlier posts arrive with the roster's pull (stored while pending, shown on Accept); later ones at once | same | `aMemberAddedLaterSeesLaterPostsAtOnceAndEarlierOnesAfterAPullFromAnyMember` |
| member added while offline, owner offline on their return | nothing until the owner is back (only the owner is known to serve the group); a member's post meanwhile is held, then filed | none: the same pull | `aMemberAddedWhileAwayLearnsOfTheGroupOnceTheOwnerIsReachable` |
| removed member | the group leaves their Groups tab and feed; nothing posted after is stored, by inline, long, or a pull from any member | same | `aRemovedMemberSeesNothingFurtherAndIsRefusedByEveryMember` |
| member who has not accepted | stored, not in the feed, not in the audience menu; all shown on Accept, and still so after a relaunch | none: as inline | `aGroupIAmAddedToWaitsForAcceptBeforeItsPostsShow` |
| member who declined | never stored after the decline | none | `declineLeavesTheGroupForEveryone` |

The "any member" half of the added-later row: the join pull goes to the owner first, then (after
retries) to one other member. That fallback is `AudienceScenarios.
authorOfflineAtPullTimeIsCoveredByAnotherMember`; here the owner always answers it, because a
member added while away cannot know who else serves the group until the owner's roster arrives.

### Membership changes

| Change | Everyone sees | Test |
|---|---|---|
| leave while the owner is offline | the leaver's app drops the group at once; when the owner returns, a roster without the leaver (revision + 1) reaches every member; the leaver stores nothing after | `aLeaveProducesANewRosterFromTheOwnerEvenIfTheOwnerWasOffline` |
| two renames reaching a member newest first | the higher revision's name, in the Groups tab and the audience menu | `outOfOrderRostersSettleOnTheHigherRevision` |
| delete | gone from every Groups tab and audience menu; its posts leave every feed | `deleteRemovesTheGroupForEveryone` |
| a forged roster from a member (revision 99, new members) | nothing changes for the owner, members or the person it names; nobody stores it | `aForgedRosterFromANonOwnerChangesNothingForAnyone` |
| decline | the same `leave` as Leave; the owner's answering roster | `declineLeavesTheGroupForEveryone` |
| a leave replayed after its author was re-added (the owner relaunches) | the author stays in; no new roster | `aLeaveReplayedAfterItsAuthorWasReAddedDoesNotRemoveThemAgain` |
| add, rename, remove by a non-owner | | none here: refused locally before any record is made (`GroupsFeatureTests.aNonOwnerIsRefused`), and a forged roster is the row above |

### Comments, reactions, and the friend route

| What | Seen by | Test |
|---|---|---|
| a member's comment and another's reaction on a group post | every member, the owner included; not a non-member friend of the commenter | `aMembersCommentOnAGroupPostIsSeenByAllMembers` |
| a member who is not my friend, opened from the member list | their profile with Add Friend; the request arrives; accepted, we are friends | `aMemberWhoIsNotMyFriendCanBeSentARequestFromTheMemberList` |

On the live mesh, that request needs the member's key and a path. Their key reaches me with any
record they authored that I stored (`AppFeature.learnKeys` hands it to `PeerKeys`) or with their
announce; the request itself is queued by `MeshRoot.sendPacket`, which asks for a path and sends on
`pathLearned`. Read, not run.

### Cost

| What | Bound | Test |
|---|---|---|
| one short post to an N-member group (N = 2, 3, 5) | exactly N-1 deliveries, no pulls | `costGuardAShortPostToAnNMemberGroupIsNMinusOneDeliveriesAndNoPulls` |

## Mutation run (2026-12-01)

One batch, reverted after; green before and after. Every scenario in this file failed except
`outOfOrderRostersSettleOnTheHigherRevision` and `aForgedRosterFromANonOwnerChangesNothingForAnyone`
(no mutation in the batch touched the roster fold or the write rule for rosters; the groups lane's
run covers those).

| Mutation | Caught by (among others) |
|---|---|
| Group scopes not added to the feed's readable scopes on `groupsChanged` | `aMemberSeesAGroupPost…`, `aMembersCommentOnAGroupPost…`, the cost guard |
| Pending groups treated as accepted (`isPending` false) | `aGroupIAmAddedToWaitsForAccept…`, `GroupsFeatureTests.aRosterAddingMeMakesTheGroupPendingNotMine` |
| A former member is not served the roster that dropped them | `aRemovedMemberSeesNothingFurther…` |
| A roster nudge from the owner of a circle that dropped me is not plausible | `aLeaveReplayedAfterItsAuthorWasReAdded…` (the re-add never arrives) |
| A failed pull for an unknown circle is not retried when its sender is reachable | `aMemberAddedWhileAwayLearnsOfTheGroup…` |
| A leave counts whenever it was issued | `aLeaveReplayedAfterItsAuthorWasReAdded…`, two `GroupsFeatureTests` |

## Found and fixed while writing these (2026-12-01)

1. **A removed member never learned of the removal.** A group roster is too large for one packet,
   so the member it removes gets a nudge, pulls, and was refused (no longer a member); their Groups
   tab and feed kept the group. Fix: `Authorization.mayReadRemoval`, the one exception to `mayRead`:
   a person listed by an earlier roster of the circle, and not by its newest, is served that newest
   roster and nothing else. It was addressed to them anyway (`Recipients.of`).
2. **Re-adding someone the newest roster dropped did not reach them.** Once they hold the roster
   that dropped them, their sync layer found a nudge about that circle implausible and never pulled
   the roster that adds them back. Fix: `SyncFeature.nudgeIsPlausible` accepts a `roster` nudge from
   the circle's owner.
3. **A member added while away, whose owner is away when they return, never learned of the group.**
   The nudge's pull failed and nothing asked again. Fix: `SyncFeature.awaitingRoster` keeps such
   (circle, sender) pairs (at most 64) and pulls again when that sender is reachable or on catch-up.
4. **The groups lane's recorded gap: a replayed leave removed its author again.** A relaunch replays
   every record in `issuedAt` order; the owner answered an old leave even though a later roster had
   re-added its author. Fix: `GroupsFeature.State.memberSince` (when each member was last added) and
   `leaveCounts`: a leave counts only if issued after the roster that last added its author.

## Known issues

None open in these scenarios. One found in the notification snapshot work is recorded in
`NotifySnapshotTests.aFriendsPostInAGroupPendingMyAcceptIsSilent` (`NotifyJudge` banners a
friend's post in a circle the snapshot does not list, so a pending group's posts from a friend
still banner; owner: SocialNotify).

## Gaps

- No scenario has a group of 64; the cap is covered by `GroupsFeatureTests`.
- The leave fix compares two phones' clocks; skew is not modelled.
- A member removed while offline is not run: on return they pull from the owner, then one other
  member, each of whom serves them the removal roster (by reading `SyncFeature.pullScope` and
  `respond`, not by a scenario).
- The pending step is local: a person who never answers stays in the roster and keeps receiving
  (storing) the group's posts; the owner sees them as a member.
- Accept is stored in `UserDefaults` (`GroupAcceptances.userDefaults`); the relaunch scenario uses
  the in-memory variant.

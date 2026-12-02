# Friend scenarios

What the friend scenarios cover, what they do not, and what they found. Method:
`ReTiCA/docs/testing-philosophy.md`. Tests: `Packages/SocialKernel/Tests/SocialFeaturesTests/FriendScenarios.swift`.

## The promise

> When two people agree to be friends, each sees the other in their friends list and can see the
> other's friends; when either ends it, both lose that; and nobody outside a friendship ever sees
> its Friends list.

## The harness

`AppWorld` (`Tests/SocialFeaturesTests/AppWorld.swift`). Each phone is one real `AppFeature` store
(onboarding, Sync, Feed, Friends, profiles, relay settings, all as shipped) with a real in-memory
SQLite `RecordStore`, an ephemeral `Signer`, and a `MeshClient` from `InMemoryFabric`. All phones
share one `TestClock` and one wall clock that moves 500 ms with every clock step.

A phone is driven only through `AppFeature` actions the screens send: onboarding's name field and
Continue, Scan and its paste field (`codeScanned`), Accept and Ignore on the Friends tab, a profile's
Add Friend, Unfriend and its confirmation, a friend row in a profile. Assertions read what the
person sees: the Friends tab's Requests, Sent and Friends lists, and the friends list on a profile
opened from the Friends tab.

### What the harness does not model

A pass says nothing about these.

- The live mesh: paths, announces, path requests, encryption, packet sizes on the wire (only the
  inline/nudge size check is real), Link timing. A friend request to a scanned contact is delivered
  by the fabric by identity; on the live mesh it waits for a path response. `MeshRuntime` queues 4
  packets per pathless destination, in memory only (see Gaps).
- An offline phone's queue. The fabric holds every packet for an offline phone and every packet an
  offline phone sends, and flushes both when it returns. The live client keeps no durable outbox
  (`SyncFeature` has none; `MeshRoot` keeps 4 per destination in memory), so a relaunch loses them.
- The push hub, APNs and the notification extension (plan 7).
- Relaunch: no scenario restarts a phone, so the launch load (`recordsLoaded`) runs on an empty
  store only (it is covered by `AppFeatureTests`).
- The SwiftUI views themselves (taps are actions, not touches).

## The matrix

Dimensions: how the request is made (scanned code, picked from a friend's friends list); the
other person's state (online, offline and back later, sending a request of their own at the same
time); the answer (accept, ignore, unfriend later, by either side); who looks (the pair, a friend of
one of them, a stranger).

### Making and ending a friendship

| # | Request made by | Recipient when sent | Answer | Requester sees | Recipient sees | Test |
|---|---|---|---|---|---|---|
| 1 | scanning their code | online | Accept | them under Friends; Sent empty | them under Friends; Requests empty | `requestAndAcceptMakesEachTheOthersFriend` |
| 2 | each scans the other's code, both off the air | offline (crossed) | none needed | each other under Friends | each other under Friends | `crossedRequestsEndAsFriends` |
| 3 | scanning their code | offline, back later | Accept after return | them under Sent until the accept arrives | nothing while away; the request under Requests on return | `aRequestToAnOfflinePersonAppearsWhenTheyReturn` |
| 4 | scanning their code | online | Accept while the requester is offline | them under Friends once back online | them under Friends at once | `anAcceptMadeWhileTheRequesterIsOfflineArrivesOnReturn` |
| 5 | picking a third person from a friend's friends list (profile, friend row, Add Friend) | online | Accept | them under Sent, then Friends | the request under Requests, then them under Friends | `aThirdPersonInAFriendsListCanBeSentARequest` |
| 6 | scanning | online | Ignore | them under Sent | nothing under Requests | none: Ignore sends nothing and is local (`FriendsFeature.ignore`), covered by `FriendsFeatureTests`; no cross-phone effect to observe |
| 7 | scanning | online | Accept, then Unfriend by the requester | not under Friends | not under Friends | `unfriendEndsItForBothAndTheRemovedPersonIsRefused` |
| 8 | scanning | online | Accept, then Unfriend by the recipient | | | none: the fold treats an unfriend from either party alike (`FriendBook` `PairState.apply`), and the record is the same kind in the same scope; row 7 covers the mechanism |
| 9 | scanning my own code | n/a: there is no recipient | n/a | "That's your own code." | n/a: nothing is sent | none: no record is made; covered by `FriendsFeatureTests` |

### Who sees a person's friends list (on their profile)

| Viewer of A's profile | Before friendship | While friends | After unfriend | Test |
|---|---|---|---|---|
| B, A's friend | "visible once you're friends" (no list) | A's friends, including B and A's other friends | no list | `afterFriendshipEachSeesTheOthersFriendsList`, `unfriendEndsItForBothAndTheRemovedPersonIsRefused` |
| C, a friend of B only | no list | no list | none: C was never in A's circle, so unfriending A–B changes nothing for C | `afterFriendshipEachSeesTheOthersFriendsList` (C's view) |
| S, a stranger who opens A's profile and pulls A's Friends circle | no list | no list, nothing stored | none: as for C | `aStrangerNeverSeesAFriendsRoster` |

### Pulls after unfriending

| Who pulls A's Friends circle | Result | Test |
|---|---|---|
| B, removed by unfriending | nothing A posted after the unfriend | `unfriendEndsItForBothAndTheRemovedPersonIsRefused` |
| S, never a friend | nothing | `aStrangerNeverSeesAFriendsRoster` |

## Mutation runs (2026-12-01)

All mutations were in `AppFeature.swift`'s wiring and reverted afterwards; the suite was green
before and after.

| Mutation | Friend scenarios that failed |
|---|---|
| Batch: Friends' `publish` not forwarded to Sync, readable scopes never shrink, comments routed nowhere, `friendsChanged` not sent to Sync | all except `aStrangerNeverSeesAFriendsRoster` |
| `friendsChanged` not sent to Sync, alone | none of the friend scenarios (the post scenario for Public posts fails; friend requests travel in direct scopes, which do not depend on Sync's friend set) |

`aStrangerNeverSeesAFriendsRoster` asserts an absence that no wiring change can create: the refusal is
`Authorization.mayRead` in the serving node and `Recipients.of`, both covered by the mutation run in
`audience-scenarios.md`. It survives every wiring mutation above, as expected.

## Known issues

None open.

### Closed: after an unfriend, each still saw the other's friends list (2026-12-01)

`unfriendEndsItForBothAndTheRemovedPersonIsRefused`: the owner's new Friends roster reaches the
members it removes (by design, so they learn of it), and `FriendsFeature.State.friendsList(of:)`
showed the newest roster held without checking that I am in it. It now shows a list only while the
newest roster I hold lists me. That is the only place another person's roster is shown as a list
(profiles take it from there; a group's member list shows only groups I am in,
`GroupsFeature.State.visibleGroups`). The scenario asserts plainly, and also that Cal, still Ada's
friend, keeps seeing her list. Unit test: `FriendsFeatureTests.
aFriendsRosterThatNoLongerListsMeHidesTheirFriendsList`. Mutation (2026-12-01, groupwire batch):
dropping the check failed both.

## The Friends cap

A Friends roster holds at most 64 people, me included (`CircleBook.maxMembers`), so I can have 63
friends. Sending a request or accepting one at 63 is refused with
`FriendsFeature.friendsLimitMessage`, and nothing is published. An accept arriving for a request I
sent before reaching the cap makes a 64th friend in the friend book but publishes no roster (every
reader would refuse one of 65) and shows the same message. Tests (both sides of the limit, 62 and
63 friends): `FriendsFeatureTests.sendingARequestStopsAtTheCap`, `acceptingStopsAtTheCap`,
`anAcceptArrivingOverTheCapPublishesNoRoster`. Not a scenario: 63 friendships through the fabric
would take minutes; the rule is local to the reducer.

## Gaps

- No scenario runs over the live mesh (`MeshRuntime`), so "a friend request to a freshly scanned
  contact is delivered after a path request" is shown only by reading `MeshRoot.sendPacket` (queue,
  then `requestPath`, flush on `pathLearned`) and `AppFeature`'s `contactLearned` route (key learned,
  path requested). Not run.
- No durable outbox: a request sent to an offline person reaches them only if the sender's app stays
  running until a path appears, or the recipient later pulls the direct scope (which they do only
  once they are friends). Accepted for now; a later plan.
- Ignore is in memory only: after a relaunch an ignored request shows again.
- Relaunch is exercised only by the group scenarios (`AppPhone.relaunch`), not here.
- A person over the Friends cap (an accept arriving at 63) is a friend whose roster entry is missing,
  so they cannot read my Friends posts; there is no way to cancel a sent request to prevent it.

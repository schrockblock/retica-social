# Audience scenarios

What the audience scenarios cover, what they do not, and what they found. The method is
`ReTiCA/docs/testing-philosophy.md`; this file is its checklist applied to the one rule ReticaSocial
must keep.

## The promise

> A post reaches the people in its audience, and nobody else, even when the person serving it is
> not the author.

In code: a record is served only to a reader allowed by `Authorization.mayRead` (with one exception,
`Authorization.mayReadRemoval`: the roster that dropped a person, to that person), and accepted
only if `Authorization.mayWrite` holds.

## The harness

`Packages/SocialKernel/Tests/SocialFeaturesTests/SocialWorld.swift`. Each phone is a real
`SyncFeature` store with a real in-memory SQLite `RecordStore`, an ephemeral `Signer`, and a
`MeshClient` from `InMemoryFabric`. All phones share one `TestClock`; `settle()` advances it in
500 ms steps until nothing has changed for 5 virtual seconds (longer than the 1 s + 3 s pull
retries).

Real: signing and verification, the inline/nudge decision (`SyncPacket`'s 383-byte check), the
circle fold, both authorization checks, the serve responder, nudge coalescing, pull retries and the
fallback to another member, held records, the store.

Faked (the edges): the network (`InMemoryFabric`), the clock, identity (ephemeral keys).

"Sees" means the record is in that phone's store. The feed (plan 5) shows exactly the stored posts
of scopes I can read, so a stored record is what the person would see; the feed itself is not run.

### What the harness does not model

A pass says nothing about any of these.

- Real packet sizes on the wire. The fabric uses `SyncPacket`'s size check to choose inline or
  nudge, but moves Swift values, not encrypted packets, and never decodes a nudge.
- Link timing. A pull is answered at once or throws at once; no latency, no timeouts, no partial
  Resources, no reply cap pressure.
- Paths. An online registered phone always has a path; `requestPath` does nothing. A delivery to an
  offline phone is queued by the fabric and flushed, in order, when it comes online, as the live
  client's pathless queue is meant to do.
- The Gaefu hub and APNs: nothing wakes a phone; "offline" is simply off the fabric.
- Friendship. Plan 4 owns the friendship fold. The harness sets `SyncFeature.State.friends` with
  `friendsChanged` and then runs `catchUp`, standing in for what plan 4 will do on accept.
- The feed fold (plan 5) and the UI.
- App relaunch (the book is rebuilt from the store on `start`, but no scenario restarts a phone).

## The matrix

Readers, relative to the author A's post:

- **member**: in the audience when A posts (a friend for Public; listed for a circle; the other
  party for Direct).
- **non-member**: known to A (they share another circle) but not in the audience.
- **removed after**: in the audience when A posts, removed after it (unfriended, or dropped from the
  roster by a new revision).
- **added after**: not in the audience when A posts, added after it.

Deliveries:

- **inline**: the post fits one packet; everyone online.
- **oversized**: it does not fit; the reader gets a nudge and pulls.
- **offline**: it fits; the reader is offline when A posts and comes online after the reader change.
- **offline + oversized**: both: the reader gets the queued nudge after the change and pulls then.

Each cell is a row of `AudienceScenarios.matrix` (one parameterized test, asserting only `sees`).

| Scope | Reader | inline | oversized | offline | offline + oversized |
|---|---|---|---|---|---|
| Public | member | sees | sees | sees | sees |
| Public | non-member | does not see | does not see | does not see | does not see |
| Public | removed after | sees (already had it) | sees (already had it) | sees (queued before removal; public anyway) | sees (pulls a public log: anyone may read) |
| Public | added after | sees (catch-up pull) | sees | sees | sees |
| Friends circle | member | sees | sees | sees | sees |
| Friends circle | non-member | does not see | does not see | does not see | does not see |
| Friends circle | removed after | sees (already had it) | sees (pulled before removal) | sees (queued before removal) | does not see (pull refused) |
| Friends circle | added after | sees (pull on joining) | sees | sees | sees |
| Group | member | sees | sees | sees | sees |
| Group | non-member | does not see | does not see | does not see | does not see |
| Group | removed after | sees (already had it) | sees (pulled before removal) | sees (queued before removal) | does not see (pull refused) |
| Group | added after | sees (pull on joining) | sees | sees | sees |
| Direct | member (the other party) | sees | sees | sees | sees |
| Direct | non-member (a third person) | does not see | does not see | does not see | does not see |
| Direct | removed after | none: a direct scope's parties are fixed by its id | none | none | none |
| Direct | added after | none: as above | none | none | none |

"Removed after, offline" sees the post because its packet was addressed while the reader was still
a member; the spec accepts that a removed member keeps what reached them. The same reader does not
see a post that needs a pull after removal: every member serving the circle holds the newer roster.

### Further scenarios (`AudienceScenarios`)

| Scenario | Asserts |
|---|---|
| `removedMemberIsRefusedByAThirdMember` | A removes R, then posts (oversized). R pulls the group from M, a member who serves it: R does not see the post; M does. |
| `authorOfflineAtPullTimeIsCoveredByAnotherMember` | X is offline when A posts (oversized); A then goes offline. X comes online, the pull from A fails, and X gets the post from M. |
| `aNonFriendWhoOpensTheProfileSeesPublicPosts` | N, not a friend, pulls A's public log: sees it (anyone may read Public). |
| `costGuardInlinePostToNMembers` (N = 2, 5, 64) | A post that fits causes exactly N-1 deliveries and no pulls. |
| `costGuardOversizedPostToNMembers` (N = 2, 5) | A post that does not fit causes exactly N-1 deliveries and N-1 pulls. |

Proof that the rows can fail: with `Authorization.mayRead` returning true and `Recipients.of`
returning every person the author knows, all 18 "does not see" rows and
`removedMemberIsRefusedByAThirdMember` fail in one run (2026-12-01).

The first run of that mutation left 6 rows passing (non-member with an oversized post, in direct
and circle scopes): the receiver's nudge check refused to pull a scope it may not read, with its
own membership test. That check now goes through `Authorization.mayRead` too, so the one rule
guards it, and the second run failed every row.

## Known issues

None found by these scenarios so far.

### Closed: a removed member never learned of a removal sent as a nudge (2026-12-01)

A roster too large for one packet (most group rosters) reached a member it removes only as a nudge,
and their pull was refused, so the circle stayed in their book and on their screens. The rule now
has one exception, `Authorization.mayReadRemoval`: a person listed by an earlier roster of a circle
and not by its newest is served that newest roster, and nothing else of the circle
(`SyncFeature.respond`). It was addressed to them anyway (`Recipients.of`). Covered by
`GroupScenarios.aRemovedMemberSeesNothingFurtherAndIsRefusedByEveryMember`; the "does not see (pull
refused)" cells above still hold, since only the roster is served. Two related sync changes:
`nudgeIsPlausible` accepts a `roster` nudge from the owner of a circle that dropped me (it may add
me again), and a failed pull of an unknown circle is retried when its sender is reachable
(`SyncFeature.State.awaitingRoster`). See `group-scenarios.md`.

## Closed: forged first roster (2026-12-01)

Until 2026-12-01 the first roster seen for a circle id fixed its owner, so a forged first roster for
an id nobody had seen yet could capture the circle (and a backdated forgery could win a
`CircleBook.rebuild`). That gap is closed: a circle's owner is now checkable from its id.

- Group and personal circles: `CircleID.derived(owner:nonce:)` is the first 16 bytes of
  `SHA256("circle" ‖ owner identity hash ‖ nonce)`; the 16-byte `nonce` travels in every roster
  (`RosterBody.nonce`). New ids come from `CircleID.mint(owner:)`.
- Friends circles: the id must be `FriendsCircle.id(of: author)`, with no nonce.
- `RosterBody.idBelongs(to:)` states the rule. `CircleBook.apply` rejects any roster that fails it,
  first roster included, and `Authorization.mayWrite` refuses such a roster (and any `roster` record
  whose body is not a `RosterBody` for its own scope), so a forgery is not even stored.
- `SocialWorld.createCircle` mints ids this way, so every scenario exercises the rule.

Covered by the `RosterIDCase` table, run against both the fold (`CirclesTests.
firstRosterMustComeFromTheIDsOwner`) and the store gate (`AuthorizationTests.
rosterForAnUnseenCircleNeedsTheIDsOwner`): a valid group, personal and friends roster are accepted;
a non-owner's roster for a derived id (as the first roster seen), a wrong nonce, a group roster
without a nonce, a friends roster on someone else's Friends id, a friends roster on a derived id,
and a friends roster carrying a nonce are rejected. Mutation (2026-12-01): `idBelongs` returning
true failed all 12 rejected rows plus the `mayWrite` row "nonMember writes roster to
unknownCircle"; reverted, all pass.

## Gaps

- No scenario relaunches a phone (book rebuilt from the store).
- No scenario covers the 500-record held bound or the 30-day have-set window.
- No scenario runs over ReTiCA's real transport (a later plan).
- The removed-reader "offline" cell depends on the fabric flushing queued packets in order; the live
  client's queue order is not tested here.

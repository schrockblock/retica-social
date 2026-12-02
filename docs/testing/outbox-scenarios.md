# Outbox scenarios

What the durable outbox scenarios cover, what they do not, and what they found. Method:
`ReTiCA/docs/testing-philosophy.md`. Plan: `docs/superpowers/plans/2026-12-02-09-outbox.md`.
Tests:

- `Packages/SocialKernel/Tests/SocialFeaturesTests/OutboxScenarios.swift` (the matrix and the
  guards, whole phones);
- `Packages/SocialKernel/Tests/SocialFeaturesTests/OutboxFanOutTests.swift` (the 63-friend guard);
- `Packages/SocialKernel/Tests/SocialStoreTests/OutboxStoreTests.swift` (the table);
- `Packages/SocialKernel/Tests/SocialMeshTests/OutboxProofTests.swift` (proofs on the real stack);
- `Packages/SocialKernel/Tests/SocialMeshTestSupportTests/FabricOutboxModelTests.swift` (the
  harness's proofs, path wait and in-flight loss, so a fault injector that injects nothing fails).

## The promise

> A record I publish reaches every recipient, once, even if they were unreachable when I sent it
> and I quit the app before a path appeared.

## How it works

`SyncFeature.publish` stores the record, writes one `outbox` row per recipient (record, recipient,
createdAt, attempts, lastTriedAt), and only then sends. A row ends at the first of:

1. a delivery proof for its packet (`MeshEvent.delivered(record:to:)`, from ReTiCA's
   `singlePacketDelivered`; see "Proofs" below);
2. the recipient naming the record in a pull's `have` list, or being served it in a pull reply
   (`SyncFeature.respond`, identified requesters only);
3. its age passing `Outbox.expiry`.

Rows are retried at launch (`SyncFeature.start`, at once), and `Outbox.reachableSettleDelay` after
`transportOnline` (every row) or `peerReachable(recipient)` (that recipient's rows); the delayed
passes are scheduled only when such rows exist. A retry rebuilds the packet from the
stored record (inline or nudge, as at publish). A try is counted only when the recipient has a path
(a packet goes on the air); a pathless recipient gets a path request instead, free. A row is not
resent within `Outbox.minRetryGap` of its last try (launch ignores the gap: nothing sent before a
quit is still waiting in memory), nor after `Outbox.maxAttempts` tries. `MeshRoot`'s in-memory path
wait stays the short-term layer: what a publish hands it for a pathless recipient is sent when the
path appears, and that counts as the row's try.

| Constant | Value | Why |
|---|---|---|
| `Outbox.expiry` | 14 days | Nbhd's TravelOutbox; after it the recipient can still pull circle and public records |
| `Outbox.minRetryGap` | 2 minutes | ReTiCA waits 6 s + 6 s per hop for a proof, plus up to a 60 s sweep; a late proof must not race a resend |
| `Outbox.maxAttempts` | 8 | bounds the packets one row can cost if the recipient is reachable but never proves (an older app version, a broken return path) |
| `Outbox.reachableSettleDelay` | 10 s | lets the proof of the packet the path wait just flushed, and the recipient's own pull (with `have`), arrive before a resend; without it, the immediate pass on `transportOnline` would resend before a returning recipient's `have` arrived (reasoned while designing `aRecordPulledFromACoMemberIsNotSentAgain`; the version without the delay was not run against that guard) |
| `MeshClient.pathlessQueueDepth` | 4 | `MeshRoot.maxPendingPerDestination`, now defined from it; the outbox assumes the newest 4 held for a recipient went when its path appeared |

### Proofs (read from ReTiCA's source, and reproduced on the real stack)

- ReTiCA gives a single-packet proof only when the RECEIVER proves explicitly
  (`TransportEndpoint.Action.proveSinglePacket(packetHash:interfaceID:identity:)`); a destination has
  no proof strategy (no PROVE_ALL). `MeshRoot` now proves every packet that reaches our
  `reticasocial.sync` destination, as `LXMFNode` does for `lxmf.delivery`.
- The sender passes `receiptToken` = record id ‖ recipient identity hash (48 bytes) on
  `.endpoint(.send)`, kept with the packet while it waits for a path; `singlePacketDelivered(token:)`
  becomes `MeshRoot` `.delegate(.delivered(token:))` and `MeshEvent.delivered(record:to:)`.
- A relay passes the proof back through its reverse table (ReTiCA `RelayProofRoutingTests`).
  Reproduced here through ReTiCA's relay in `OutboxProofTests`.
- A receipt lives 6 s + 6 s per hop (plus up to one 60 s sweep) and expires silently. Nothing
  reports "no proof": the outbox's own retry rules are the only failure authority.
- **Pushed packets give no proof in practice.** A packet the Gaefu hub held and the app later
  injects from the notification inbox (`MeshRuntime.injectPushed`) is proved by the app on the
  interface it is credited to (the first relay slot, else `push`, which ReTiCA's `proveSingle`
  drops as unregistered). By then the sender's receipt has long expired, and the relay's reverse
  entry lives 480 s. NOT verified against a live hub. Such rows end by rule 2 (the recipient's next
  pull from me names it in `have`) or rule 3. A proof from the notification extension (as ReTiCAMsgr
  does) is not part of this plan.
- A proof means the recipient's device decrypted the packet, not that the app stored it: a record
  the receiver refuses (unauthorized) still ends the row. Resending would not change that.

## The harness

`AppWorld` (`Tests/SocialFeaturesTests/AppWorld.swift`): each phone is one real `AppFeature` store
with real in-memory SQLite `RecordStore` and `OutboxStore` (both kept across `relaunch`, which builds
a new store, re-registers on the fabric and loses whatever the old process held in memory), an
ephemeral `Signer`, and a `MeshClient` from `InMemoryFabric`. One `TestClock`, one wall clock;
`jumpWallClock` moves the wall clock alone (days passing).

The outbox scenarios set `fabric.offlinePackets = .lostUnlessResent`: a packet to an offline
recipient waits in the sender's memory only (at most 4 per recipient, as `MeshRoot`), goes when the
recipient comes online, and is lost if the sender relaunches first. The default mode
(`heldForRecipient`, which every older scenario uses) holds packets for the recipient like a push
hub, with no proof. `fabric.dropNextPackets(to:)` loses packets in flight (no event, no proof).
Proofs are on by default: a packet handed over live yields `.delivered` to an online sender.

### What the harness does not model

A pass says nothing about these.

- Real paths: in the fabric an online node always has a path, and `requestPath` does nothing. Live,
  a relaunched sender has no paths until it asks; the outbox asks, and relies on the answer
  arriving as an announce (`peerReachable`). That a path response surfaces as `peerReachable` is
  read from `MeshRoot` (it does not filter `isPathResponse`), not tested.
- Proof timing: fabric proofs are instant and never lost on the way back while the packet arrived.
  A proof lost on the way back costs one more packet after `minRetryGap` (bounded by
  `maxAttempts`); not scenario-tested.
- The push hub and the notification extension: no scenario injects pushed packets.
- Retry triggers other than relaunch, `transportOnline` and `peerReachable`: there is no periodic
  timer (see Gaps).
- Old app versions that never prove.
- The block lane's mesh decorator is installed in `AppWorld`; retries go through `mesh.deliver`, so
  it filters them as it filters publishes. Not scenario-tested together.

## The matrix

Rows: record kind and scope. Columns: what happens between publish and arrival. Every cell asserts
what the recipient sees, exactly once. "via" names what carried it in that cell. Tests are in
`OutboxScenarios`, parameterized over `OutboxKind`, named `<column test>(<kind>)`.

Kinds (who sends to whom; how the recipient sees it):

| Kind | Scope | Sender to recipient | Recipient sees | Recipient pulls it on its own when I become reachable? |
|---|---|---|---|---|
| `friendRequest` | `direct` | Ada scans Bob's code | Ada under Requests, once | no: not friends yet, nothing shared to pull |
| `friendAccept` | `direct` | Bob accepts Ada's request | Bob under Friends, once | no: Ada is not Bob's friend until the accept arrives |
| `unfriend` | `direct` | Ada unfriends Bob | Ada gone from Friends | yes: Bob still pulls our direct log |
| `shortPost` | Ada's Friends circle, inline | Ada posts to Friends | the post in the feed, once | yes: Bob pulls Ada's Friends circle |
| `longPost` | Ada's Friends circle, nudge | Ada posts 1,200 characters | the post in the feed, once | yes |
| `rosterAdd` | a new group | Ada creates a group with Bob | the group under pending, once | no: Bob does not know the circle |
| `comment` | Ada's Friends circle | Bob comments on Ada's post; recipient Cal (Ada's other friend) | the comment under the post, once | yes: Cal pulls Ada's Friends circle from Bob |

Columns:

- **A. reachable at send** (`reachableAtSend`): via the packet; the proof ends the row.
- **B. unreachable, then reachable while I stay running** (`unreachableThenReachable`): via the
  path wait (`MeshRoot`'s queue, the fabric's sender queue), proof ends the row.
- **C. unreachable, I quit and relaunch, then reachable** (`unreachableAcrossRelaunch`): the path
  wait is lost; via the outbox's retry on `peerReachable` (and, for pull-backed kinds, also the
  recipient's pull, whichever lands first; the other is a no-op).
- **D. never reachable within expiry** (`unreachablePastExpiry`): the row ends at 14 days having
  cost no packet; the recipient comes back on day 15.
- **E. reachable, but the packet is lost in flight** (`lostInFlight`): no proof; the row stays;
  after `minRetryGap` the recipient's next `peerReachable` resends it.
- **F. the recipient already got it another way** (`gotItFromACoMember`): the recipient pulls it
  from a co-member while I am offline; when I return, my row ends (by its pull's `have`, or by the
  proof of the copy my still-running path wait sends as I come back: a duplicate on the air, not
  on screen). The guard `aRecordPulledFromACoMemberIsNotSentAgain` isolates the `have` rule by
  relaunching me first.

| Kind | A | B | C | D | E | F |
|---|---|---|---|---|---|---|
| `friendRequest` | seen once | seen once | seen once (outbox) | NOT seen: accepted limit, row expired (see Gaps) | seen once (outbox resend) | none: a direct scope has two parties; only I hold the request |
| `friendAccept` | seen once | seen once | seen once (outbox) | NOT seen: accepted limit, as above | seen once (outbox resend) | none: only I hold the accept |
| `unfriend` | seen | seen | seen (outbox or Bob's pull) | seen (Bob's pull of our direct log; row expired) | seen (resend or pull) | none: only I hold the unfriend |
| `shortPost` | seen once | seen once | seen once | seen once (Bob's pull; row expired) | seen once | seen once (from Cal), row ended |
| `longPost` | seen once | seen once | seen once | seen once (pull) | seen once | seen once (from Cal), row ended |
| `rosterAdd` | seen once | seen once | seen once (outbox) | NOT seen: accepted limit, as above | seen once (outbox resend) | none: only the owner sends a roster, and someone not yet in a group cannot ask a co-member for a circle it does not know (`SyncFeature.catchUp` reads only known circles) |
| `comment` | seen once | seen once | seen once | seen once (Cal's pull from Bob; row expired) | seen once | seen once (Cal pulls from Ada), row ended |

Every cell above except D also asserts that the sender's row for that record and recipient ended.
Column D asserts the row expired and that the recipient cost no packet.

Which cells the outbox alone carries was checked by mutation: with retries that never send
(`outboxPass` skipping `mesh.deliver`), exactly `friendRequest`, `friendAccept` and `rosterAdd`
in columns C and E stop being seen. Every other kind still arrives there by the recipient's own
pull, as the "via" notes say.

### Guards (what the fix costs)

| Guard | Bound | Test |
|---|---|---|
| A delivered record is not sent again | exactly 1 packet of a proved friend request to Bob, through a relaunch, Bob going off and on after `minRetryGap`, and Ada going off and on | `OutboxScenarios.aDeliveredRecordIsNotSentAgain` |
| A recipient who got it another way is not sent it again by the outbox | 0 packets from Ada to Bob after Ada relaunched while Bob was away and Bob pulled the post from Cal | `OutboxScenarios.aRecordPulledFromACoMemberIsNotSentAgain` |
| A reachable recipient that never proves costs at most `maxAttempts` packets over the row's life | exactly `Outbox.maxAttempts` packets over 20 reachability changes spaced past `minRetryGap`, then the row ends at expiry with no more | `OutboxScenarios.aRecipientThatNeverProvesCostsAtMostMaxAttemptsPackets` |
| An unreachable recipient costs no packet at all | 0 packets over 14 days of relaunches and reconnects; the row ends at expiry | `unreachablePastExpiry` (every kind) |
| Fan-out to 63 friends with 3 offline leaves exactly 3 rows | 3 rows, the 3 offline friends | `OutboxFanOutTests.fanOutToSixtyThreeFriendsWithThreeOfflineLeavesExactlyThreeRows` |

### The real stack

| Claim | Test |
|---|---|
| A packet sent by `MeshClient.live` through ReTiCA's relay is proved by the recipient's `MeshRoot` and surfaces on the sender as `.delivered(record:to:)` for that record and recipient, once per recipient | `OutboxProofTests.aProofComesBackThroughTheRelayForEachRecipient` |
| A packet held while the recipient had no path is proved when the path wait flushes it | `OutboxProofTests.aPacketHeldForAPathIsProvedWhenItGoes` |
| No proof without delivery: a stopped recipient yields none | `OutboxProofTests.aStoppedRecipientProvesNothing` |

That `.delivered` ends the row is covered on the fabric (column A, guard 1); `SocialMeshTests` does
not link `SocialFeatures`, so no single test runs SyncFeature over the live client.

## Known issues

None recorded: every scenario passes as written.

## History

| Fix | What the person saw | Scenario | Commit |
|---|---|---|---|
| Durable outbox (this plan) | A friend request, accept or group invitation sent to someone offline was lost for good if the sender quit before a path appeared | `unreachableAcrossRelaunch(friendRequest / friendAccept / rosterAdd)` | uncommitted |

## Older scenarios run with the outbox on

`AppWorld` now gives every phone a real outbox, and the fabric proves live packets. Every older
`AppWorld` scenario (friends, posts, groups, blocking) runs with both. They keep the default
`heldForRecipient` mode, so for them an offline recipient still gets held packets on return.
All of them passed unchanged.

## Gaps

- **A direct record (friend request, accept) or a group roster to someone unreachable for more than
  14 days is never delivered.** The row expires and nothing else carries it: the recipient does not
  pull direct scopes from non-friends or circles it does not know. The sender keeps seeing "Sent".
  Accepted by the plan (decision 3); a longer expiry for direct and roster rows would close it.
- **No periodic retry.** A packet lost in flight with no later trigger (launch, `transportOnline`,
  the recipient's `peerReachable`) waits until one comes. Two phones that stay online and never
  re-announce keep the row until then.
- **More than 4 records queued for one pathless recipient in one run:** the outbox assumes the newest
  4 went with the path; older ones are resent at once on `peerReachable`, but if the path wait
  dropped one of the newest 4 for another reason, it waits for the next trigger after
  `minRetryGap`.
- **Duplicates on the air (not on screen):** a row tried just before a quit is tried again at
  launch (the gap is ignored there), and a still-running sender whose path wait flushes a packet
  for a recipient that also had a resend due may send twice. Each costs a packet, bounded by
  `maxAttempts`; the record is stored once.
- **Pushed packets** (see Proofs): rows for packets delivered via the hub end only by `have` or
  expiry. Not tested against a live hub.
- **A row survives an unfriend or a removal from a group**: rows are addressed at publish, so a
  retry still sends a record the recipient was entitled to when it was published. The block lane's
  decorator filters blocked recipients on every send, retries included.
- **Rows for records deleted from the store** end at the next pass; records are never deleted
  today.

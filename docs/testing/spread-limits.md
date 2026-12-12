# Spread limits

What the spread simulation measured for public groups, with the plan's numbers, from 100 to
100,000 members. Plan: `docs/superpowers/plans/2026-12-02-10-public-groups.md`, Task 1. Spec:
`docs/superpowers/specs/2026-12-02-large-groups-design.md`, "Decisions (2026-12-02)".

Code and tests:

- `Packages/SocialKernel/Sources/SocialKernel/Spread.swift`: `SpreadLimits`, `Spread.seeds`,
  `Spread.forwardTargets` (the real functions the app will call).
- `Packages/SocialKernel/Tests/SocialKernelTests/SpreadTests.swift`: the rules, one test each.
- `Packages/SocialKernel/Tests/SocialKernelTests/SpreadSimulationTests.swift`: the model, the four
  guards that run in the normal suite, and `publishLimitsTable`, which produced the table below.

To reproduce the table (about 7 minutes on the machine that made it):

```
SPREAD_REPORT=1 swift test --package-path Packages/SocialKernel --scratch-path /tmp/ReticaSocial/dd-kernel/spm --filter publishLimitsTable
```

## The model

A discrete-event model of one post, ported from the Python planning model
(`docs/superpowers/specs/2026-12-02-large-groups-model.py`), that calls the real `Spread.seeds`
and `Spread.forwardTargets`:

- Every member is awake 07:00 to 23:00 and opens the app `opens` times per awake day, for a fixed
  number of minutes each (busy: 6 opens of 3 minutes; quiet: 2 opens of 2 minutes). The open
  times follow the Python model's distribution (a chance each awake minute), sampled by geometric
  gaps so 100,000 members can be scheduled quickly.
- The author posts at 12:00 on day one and is online then.
- The author sends to `Spread.seeds` (32 members; no "interested" people are modelled).
- A packet to a sleeping member waits in its push inbox and is read at its next open; to an awake
  member it is read at once.
- A member that reads the post for the first time while awake, within 24 hours of the post,
  forwards it to `Spread.forwardTargets`, excluding the author and the member it came from.
- An awake member without the post reconciles at open and every 5 minutes with up to 3 other
  awake members, and gets it if any of them holds it.
- Packets counted are pushes only (seeds and forwards). Reconcile pulls that fetched the post are
  counted separately ("Pulls that fetched it").
- "First look": the share of non-author members holding the post at the end of their first
  session that starts after the post; "second look" likewise for the second.
- "Bytes of every join": one signed `join` record measured (466 bytes) times the member count,
  which is what a phone holds once it has paged the whole member list.

## The table

Measured on 2026-12-03, debug build. Fixed seeds, so the figures repeat run to run.

| Members | Group | Simulated | First look | Second look | Held after 3 days | Total packets | Packets per member | Author packets | Most by another phone | Pulls that fetched it | Bytes of every join |
|---|---|---|---|---|---|---|---|---|---|---|---|
| 100 | busy | 40 runs, 3 days | 94.2% | 99.4% | 100.0% | 328 | 3.28 | 32 | 3 | 19 | 47 KB |
| 100 | quiet | 40 runs, 3 days | 78.8% | 92.6% | 98.4% | 268 | 2.68 | 32 | 3 | 12 | 47 KB |
| 1,000 | busy | 4 runs, 3 days | 99.1% | 100.0% | 100.0% | 2,026 | 2.03 | 32 | 2 | 412 | 466 KB |
| 1,000 | quiet | 4 runs, 3 days | 93.7% | 99.7% | 99.5% | 1,725 | 1.73 | 32 | 2 | 410 | 466 KB |
| 10,000 | busy | 1 run, 3 days | 98.9% | 100.0% | 100.0% | 10,009 | 1.00 | 32 | 1 | 6,312 | 4.7 MB |
| 10,000 | quiet | 1 run, 3 days | 99.3% | 100.0% | 99.5% | 8,615 | 0.86 | 32 | 1 | 6,367 | 4.7 MB |
| 100,000 | busy | 1 run, 3 days, forwards from 2,000 known members | 96.2% | 100.0% | 100.0% | 99,763 | 1.00 | 32 | 1 | 68,780 | 46.6 MB |
| 100,000 | quiet | 1 run, 3 days, forwards from 2,000 known members | 99.1% | 100.0% | 99.5% | 86,369 | 0.86 | 32 | 1 | 68,752 | 46.6 MB |

Wall time per row: under 1 second at 100, about 1 second at 1,000, 65 to 72 seconds at 10,000,
130 to 165 seconds at 100,000.

**Reduced at 100,000 members.** Simulating every forwarder choosing from all 100,000 members is
10^10 hashes, far beyond the ten-minute budget. At that size each phone's forward targets are drawn
by the real `Spread.forwardTargets` from one of 64 random 2,000-member partial lists (phone `i`
uses list `i % 64`), as a phone that has paged four member pages would. `forward(knownMembers:)` is
1 for both 2,000 and 100,000, so the number forwarded is the same; only who they are drawn from
differs. Seeds and reconcile pulls use all 100,000. The 10,000 and 1,000 rows are not reduced.
Rows at 10,000 and above are single runs; the 1,000 busy row shows how much single runs vary (see
"Variation" below).

## What it shows

- **No size up to 100,000 misses 90% at second look.** Every row is at 92.6% or above at the
  second look; the lowest is the quiet group of 100.
- **No size up to 100,000 exceeds 50 MB of joins**, but 100,000 is close: 46.6 MB. At 466 bytes a
  join, 50 MB is crossed at about 107,000 members. That is where holding every `join` on every
  phone first breaks, before coverage or traffic does.
- **The quiet group of 100 is the weakest case**, as the planning model said: 78.8% at first look.
  Without forwarding the same group reaches 43.5% at first look (`quietHundredIsRescuedByForwarding`),
  so forwarding is what carries it.
- **Large groups are carried by pulls.** From 1,000 members up, more than half of members get the
  post by reconciling with someone awake, not by a push.
- **Per-phone traffic is bounded at every size**: the author sends 32, every other phone at most
  3, 2 or 1 by size. Total pushes per member fall from 3.3 at 100 to 1.0 or below from 10,000 up.
- **The 100,000 busy group's first look (96.2%) is below the 10,000's (98.9%)**. Both are single
  runs, and single runs at 1,000 range from 95.7% to 100% (below), so this is not evidence of a
  trend; more runs at 100,000 would be needed to say.

## Variation

The busy 1,000 guard (`busyThousandReachesEveryoneAtFirstLook`, at least 99% at first look) is
close to its line. In a 64-run sample (seeds 9,000 to 9,063) the mean first look was 99.4% and the
lowest single run 95.7%. The guard therefore takes the mean of 12 runs (seeds 9,000 to 9,011:
99.4%). With 2 runs it failed on one seed pair (95.0%), which is why it does not use fewer.

## The guards in the normal suite

| Guard | Requirement | Measured |
|---|---|---|
| `busyThousandReachesEveryoneAtFirstLook` | at least 99% at first look, author 32, others at most 2 | 99.4% (mean of 12 runs), author 32, others at most 2 |
| `quietHundredIsRescuedByForwarding` | at least 65% first look, 80% second; at least 15 points better than without forwarding | 79.3% first, 93.0% second; 43.5% first without forwarding (40 runs each) |
| `noPhoneExceedsItsBudget` | author at most 32, every other phone at most `forward(knownMembers:)` | 100: 32 and 3; 300: 32 and 2; 1,000: 32 and 2; 3,000: 32 and 1 |
| `totalTrafficPerMemberIsBounded` | at most 4 packets per member | 100: 329 (3.29); 300: 628 (2.09); 1,000: 2,026 (2.03); 3,000: 3,027 (1.01) |

The whole suite of guards takes about 10 seconds.

## What the model leaves out

All of these make reality worse than the table (copied from the spec):

- every record fits one packet (a long post needs a live pull from a holder);
- every push arrives;
- any two online phones can reach each other at once;
- everyone is in one time zone;
- nobody posts while a thousand others do.

And, specific to this model:

- one record at a time: the per-author forward limit (20 an hour) never binds;
- no "interested" people, so seeds are all chosen by hash;
- no always-on members (a Mac left running), which the planning model showed help a great deal;
- reconcile pulls cost nothing and always succeed when the peer holds the record;
- members never join or leave during the run, and every phone knows every member (except the
  100,000 rows, above);
- what a real hub and real radios do at these sizes can only be learned on devices.

## Photos

A photo post spreads as any post does, and its thumbnail goes with it. The larger sizes are fetched
by each phone that looks at the photo, from a phone that holds them. This section asks who that
phone is in a large group, and whether the author's phone can carry it. The scenarios at a dozen
phones are in `docs/testing/photo-scenarios.md`.

### The model

`PhotoViewing` in `SpreadSimulationTests.swift`, run after `SpreadSimulation` on the same members
and sessions, in seconds. It drives the real `BlobRules.candidates` and reads the real
`MediaLimits`; the rest is model.

- Each member who got the post looks at its photo with probability one half, at a random second of
  the minute the post arrived. The thumbnail came with the post.
- The viewer's phone asks its candidates in order: the phone the post came from, six others chosen
  by hash, the author last (the group is above 64). A candidate that is not open is skipped. One
  that does not hold the screen size refuses. One already serving four says busy. Otherwise it
  serves, which takes 2 seconds, and the viewer then holds the size and serves it in turn.
- If nobody gave it and someone was busy, the phone asks again after 2, 5 and 15 seconds. After
  that the fetch has failed. A failed fetch is tried again when one of its candidates opens while
  the viewer is still open, and when the viewer next opens the app.
- Only the author holds the screen size at the start. "Always on" keeps the author's phone open for
  the whole three days (a Mac left running, or an author who keeps the app open).
- **Seeds fetch the screen size on receipt** (the spec's rule of 2026-12-11; `seedsFetchScreen`,
  on by default, as in the app). A phone that got the post straight from the author, within a day
  of the post, starts a fetch of the screen size at the moment it got the post. It was open then,
  since the model only hands a phone the post while it is open. The fetch is the one a viewer
  makes: the author as source, then six others, the same limit of four at once, the same busy
  waits, the same retries (when a candidate opens while the seed is open, and at the seed's next
  open). A seed that also looks starts nothing more when it looks, because the app treats the
  photo as already wanted. A seed that has the screen size serves it like any other holder.
  Phones that get the post from the author are the up to 32 seeds plus anyone who pulled it from
  the author while the author was open; in a busy group of 1,000 that is about 35 per post.
- The model has one photo per post. A seed's fetch is therefore one screen size, counted at the
  spec's ceiling of 300,000 bytes. A post with ten photos would cost each seed ten times that.
- The author's 30-second hold after posting is not modelled. The spread model moves in whole
  minutes, and the author's posting session already lasts the whole session (3 minutes busy, 2
  quiet), longer than the hold.

### The table

Three days after the post. Each row is printed twice, with the seed rule off and on, from the same
spread and the same viewers. Print it again with `SPREAD_REPORT=1 swift test --filter
publishPhotoTable` (about 11 minutes).

The "off" rows were measured on 2026-12-10, before the rule existed. On 2026-12-11 the model with
the rule switched off printed every one of those figures again, unchanged. The "on" rows were
measured on 2026-12-11, debug build, fixed seeds.

| Members | Group | Author's phone | Seeds fetch | Runs | Viewers | Got it while looking | Got it within 3 days | Served by the author | Asked the author | Median wait | 95th percentile wait | Author's busiest minute: served | asked | Author said busy | Got the post from the author | Seed-fetched | Seeds that got it | Seed bytes | Author's transfers | Most served at once |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 100 | busy | as any member's | off | 40 | 2,026 | 5.9% | 61.0% | 32.2% | 32.2% | 26.9 h | 54.1 h | 5 | 6 | 1 | 1,295 | 0 | 0 | 0 | 653 | 4 |
| 100 | busy | as any member's | **on** | 40 | 2,026 | 6.8% | 69.9% | 29.6% | 29.6% | 26.4 h | 53.8 h | 5 | 6 | 1 | 1,295 | 1,294 | 882 | 264.6 MB | 830 | 4 |
| 100 | busy | always on | off | 40 | 2,026 | 100.0% | 100.0% | 88.6% | 88.6% | 2 s | 2 s | 3 | 3 | 0 | 1,295 | 0 | 0 | 0 | 1,795 | 2 |
| 100 | busy | always on | **on** | 40 | 2,026 | 100.0% | 100.0% | 83.5% | 83.5% | 2 s | 2 s | 3 | 3 | 0 | 1,295 | 1,294 | 1,294 | 388.2 MB | 2,353 | 3 |
| 100 | quiet | as any member's | off | 40 | 1,996 | 1.3% | 3.9% | 3.5% | 3.5% | 11.6 h | 48.3 h | 3 | 3 | 0 | 1,292 | 0 | 0 | 0 | 69 | 2 |
| 100 | quiet | as any member's | **on** | 40 | 1,996 | 1.4% | 4.3% | 3.5% | 3.5% | 11.6 h | 48.3 h | 3 | 3 | 0 | 1,292 | 1,134 | 71 | 21.3 MB | 105 | 2 |
| 100 | quiet | always on | off | 40 | 1,996 | 100.0% | 100.0% | 94.5% | 94.5% | 2 s | 2 s | 2 | 2 | 0 | 1,292 | 0 | 0 | 0 | 1,887 | 1 |
| 100 | quiet | always on | **on** | 40 | 1,996 | 100.0% | 100.0% | 91.4% | 91.4% | 2 s | 2 s | 2 | 2 | 0 | 1,292 | 1,134 | 1,134 | 340.2 MB | 2,394 | 2 |
| 1,000 | busy | as any member's | off | 4 | 2,047 | 6.0% | 56.1% | 28.0% | 28.3% | 26.2 h | 53.4 h | 14 | 32 | 195 | 139 | 0 | 0 | 0 | 574 | 4 |
| 1,000 | busy | as any member's | **on** | 4 | 2,047 | 6.4% | 57.4% | 27.3% | 27.6% | 25.9 h | 53.1 h | 14 | 32 | 205 | 139 | 139 | 84 | 25.2 MB | 582 | 4 |
| 1,000 | busy | always on | off | 4 | 2,047 | 100.0% | 100.0% | 76.7% | 76.7% | 2 s | 2 s | 6 | 6 | 0 | 139 | 0 | 0 | 0 | 1,571 | 3 |
| 1,000 | busy | always on | **on** | 4 | 2,047 | 100.0% | 100.0% | 75.5% | 75.5% | 2 s | 2 s | 6 | 6 | 0 | 139 | 139 | 139 | 41.7 MB | 1,612 | 3 |
| 1,000 | quiet | as any member's | off | 4 | 2,032 | 1.3% | 3.2% | 2.5% | 2.5% | 10.6 h | 45.0 h | 5 | 6 | 1 | 137 | 0 | 0 | 0 | 51 | 4 |
| 1,000 | quiet | as any member's | **on** | 4 | 2,032 | 2.1% | 4.2% | 2.3% | 2.3% | 25 s | 43.7 h | 5 | 6 | 2 | 137 | 112 | 14 | 4.2 MB | 54 | 4 |
| 1,000 | quiet | always on | off | 4 | 2,032 | 100.0% | 100.0% | 79.8% | 79.8% | 2 s | 2 s | 5 | 5 | 0 | 137 | 0 | 0 | 0 | 1,621 | 2 |
| 1,000 | quiet | always on | **on** | 4 | 2,032 | 100.0% | 100.0% | 78.4% | 78.4% | 2 s | 2 s | 5 | 5 | 0 | 137 | 112 | 112 | 33.6 MB | 1,643 | 3 |
| 10,000 | busy | as any member's | off | 1 | 5,005 | 6.6% | 32.0% | 10.3% | 22.2% | 28.2 h | 54.8 h | 38 | 326 | 3,266 | 37 | 0 | 0 | 0 | 516 | 4 |
| 10,000 | busy | as any member's | **on** | 1 | 5,005 | 6.6% | 32.3% | 10.2% | 22.1% | 28.1 h | 54.8 h | 38 | 326 | 3,285 | 37 | 37 | 12 | 3.6 MB | 518 | 4 |
| 10,000 | busy | always on | off | 1 | 5,005 | 100.0% | 100.0% | 66.0% | 66.0% | 2 s | 2 s | 25 | 26 | 2 | 37 | 0 | 0 | 0 | 3,301 | 4 |
| 10,000 | busy | always on | **on** | 1 | 5,005 | 100.0% | 100.0% | 65.7% | 65.7% | 2 s | 2 s | 25 | 26 | 2 | 37 | 37 | 37 | 11.1 MB | 3,309 | 4 |
| 10,000 | quiet | as any member's | off | 1 | 4,982 | 0.8% | 2.7% | 2.2% | 2.7% | 16.2 h | 43.7 h | 17 | 79 | 207 | 38 | 0 | 0 | 0 | 108 | 4 |
| 10,000 | quiet | as any member's | **on** | 1 | 4,982 | 0.8% | 2.6% | 2.1% | 2.6% | 16.2 h | 43.7 h | 17 | 79 | 215 | 38 | 35 | 8 | 2.4 MB | 110 | 4 |
| 10,000 | quiet | always on | off | 1 | 4,982 | 100.0% | 100.0% | 70.9% | 70.9% | 2 s | 2 s | 15 | 15 | 1 | 38 | 0 | 0 | 0 | 3,530 | 4 |
| 10,000 | quiet | always on | **on** | 1 | 4,982 | 100.0% | 100.0% | 70.7% | 70.7% | 2 s | 2 s | 15 | 15 | 1 | 38 | 35 | 35 | 10.5 MB | 3,541 | 4 |

"Viewers" and the counts after it are summed over the runs. The shares are of viewers. The waits
are over the viewers who got it; a seed that had the screen size before it looked waited 0
seconds. "Seed bytes" is transfers to seeds times 300,000 (one photo per post). "Author's
transfers" counts everything the author's phone served, to viewers and to seeds. "Most served at
once" is the most transfers any one phone was serving at the same moment.

The only figure in the "off" rows that had not been printed before is the last group of columns
(from "Got the post from the author" on), which did not exist on 2026-12-10.

### What it shows

- **The thumbnail costs nothing extra.** In a group of 1,000, busy or quiet, every phone that got
  the post got its thumbnail in the same exchange; no thumbnail was fetched on its own.
- **When the author's phone is open as rarely as anyone's, most people who look see only the
  thumbnail.** In a busy group about 6 viewers in 100 get the screen size while they are looking.
  Within three days 56 to 61 in 100 have it at 100 and 1,000 members, and 32 in 100 at 10,000; the
  typical wait is a day. In a quiet group about 1 in 100 get it while looking and 3 or 4 in 100
  within three days. The cause is that only a phone that has looked at the photo holds the screen
  size, and the eight phones a viewer asks are almost never open at the same moment as the viewer.
  This is the spec's known limit (no holder reachable) at the size where it is the usual case, not
  the rare one.
- **When the author's phone stays on, everyone gets it in 2 seconds, and the author's phone serves
  most of them:** 89 to 95 in 100 at 100 members, 77 to 80 at 1,000, 66 to 71 at 10,000. The order
  of asking works as designed (nobody was served by the author while another of their candidates
  could have served), but the candidates before the author can rarely serve.
- **The author's phone is not overwhelmed when it stays on.** Its busiest minute at 10,000 members
  was 25 transfers; four at once at 2 seconds each allows 120. It said "busy" twice.
- **It is overwhelmed when it opens rarely in a busy group of 10,000.** Viewers pile up while it is
  away. In its busiest minute 326 phones asked it and 38 were served; it said "busy" 3,266 times
  over the three days, and fewer than half of the phones that asked it got the photo from it
  (22.2% asked, 10.3% served). At 1,000 it said "busy" 195 times and nearly everyone who asked was
  served.

The bullets above describe the "off" rows. The seed rule was added on 2026-12-11 to fix the second
and third. Measured with it on:

- **The rule hardly changes what viewers see.** In a busy group of 1,000 with an ordinary author's
  phone, viewers who get the screen size while they look go from 6.0% to 6.4%, and within three
  days from 56.1% to 57.4%. At 10,000 the change is under half a point either way. The largest
  gain is in a busy group of 100, where the 32 seeds are a third of the group: within three days
  goes from 61.0% to 69.9%, while looking from 5.9% to 6.8%.
- **Why.** The seeds do get the screen size: with the author's phone always on, every seed got it;
  with an ordinary author's phone, 84 of 139 seeds in the
  busy 1,000 runs have it by the end of three days. But a viewer only asks the phone the post came
  from, six phones chosen by hash and the author, and only while both are open. About 2% of phones
  are open at a time, so a viewer rarely finds a seed open when it looks. In the model, the
  problem is not that too few phones hold the screen size; it is that the holders are closed when
  the viewer looks. The seed rule adds holders and does not change who is open.
- **The author's phone serves about the same share.** With the author's phone always on, the share
  of viewers it serves goes from 88.6% to 83.5% at 100 members, 76.7% to 75.5% at 1,000 and 66.0%
  to 65.7% at 10,000. Its busiest minute is unchanged at every size (6 served, 6 asked, at 1,000;
  25 and 26 at 10,000). It does more work in total, because it also serves the seeds: 1,612
  transfers instead of 1,571 over the four 1,000 runs, about 10 more per post.
- **It does not relieve the rarely-open author in a busy 10,000.** The author's busiest minute
  stays at 38 served and 326 asked, and it says "busy" 3,285 times instead of 3,266. Of the 37
  phones that got the post from the author, 12 got the screen size.
- **What it costs.** Only phones that got the post straight from the author seed-fetch: at 1,000
  and 10,000, about 35 per post (139 over four runs; 37 in one run). Each fetches once, one screen
  size of 300,000 bytes per photo. In the busy 1,000 runs that is 41.7 MB over four posts with the
  author always on (about 10.4 MB per post of one photo, all seeds served), 25.2 MB with an
  ordinary author's phone. A post of ten photos would cost each seed 3,000,000 bytes and the group
  about 104 MB (inferred from the per-photo figure, not simulated). In a group of 100 a third of
  the members are seeds, so the cost there is a third of the group fetching every photo whether or
  not they look (264.6 MB to 388.2 MB over 40 posts). No phone served more than 4 at once.
- **The waits for seeds.** The median wait in the quiet 1,000 row drops from 10.6 hours to 25
  seconds. That is not a faster fetch for viewers in general. Only 85 viewers got the screen size
  at all, and at least half of them waited 25 seconds or less; seeds that had it before they
  looked count as 0. (That these are mostly seeds is inferred from the off row, where the median
  is 10.6 hours; the model does not print waits by kind of viewer.)

### The guards in the normal suite

| Guard | Requirement | Measured |
|---|---|---|
| `thumbsCostNoExtraFetches` | 1,000 members, busy and quiet: no thumbnail fetched on its own, and the post reached at least 95% | 0 and 0; the post reached 100% and 99% |
| `theAuthorIsNeverAskedByMoreThanHalfTheViewersAtAThousand`, author's phone as any member's | busy 1,000, 4 runs, seed rule on: at most half the viewers ask the author | 33.5% (666 of 1,988); 34.0% (675) before the rule |
| the same, author's phone always on | everyone gets it; nobody is served by the author while another candidate could serve; at least 300 are served by others; at most half ask the author | all 1,988 got it; 0; 458 (436 before the rule); **77.0% (1,530 of 1,988; 78.1% before the rule): still fails, recorded as a known issue** |
| `seedsFetchingTheScreenSizeHelpViewersOfAnOrdinaryAuthor` | busy 1,000, 4 runs, author's phone as any member's, the same viewers with the rule on and off: more get the screen size while looking, and more within three days; and (known issue) more than half get it while looking | 1,988 viewers either way; while looking 138 on, 132 off (6.9% and 6.6%); within three days 1,324 on, 1,300 off; **6.9% is far from half: recorded as a known issue** |
| `seedFetchesAreBoundedByThePhonesTheAuthorReached` | busy 1,000, 4 runs, author's phone as any member's and always on: no run has more seed fetches than phones that got the post from the author; each seed is sent the screen size at most once; seed bytes at most (phones from the author) × 300,000; no phone serves more than 4 at once | 141 got the post from the author, 139 seed-fetched (two got it after a day); as any member's: 92 seeds got it, 92 transfers, 27.6 MB, at most 4 at once; always on: 139, 139, 41.7 MB, at most 3 |

The first row of the author guard is the plan's figure. It holds, but not because of whom a phone
asks first: with the order of asking inverted in `BlobRules.candidates` it still measures 35.3%,
because an author's phone that is open 2% of the day is rarely found by anyone. The always-on rows
are the ones that depend on the order, and they fail when it is inverted (458 served needlessly by
the author, 0 by others). The last figure fails with the seed rule on as it did without it. It was
not loosened: it stays in `withKnownIssue`, with the new figure and the reason (the seeds hold the
screen size, but are rarely open when a viewer asks them). In the model, the rule the spec named
as the next step is not enough; what would be is a design question.

The two seed guards are both met as stated, except the hope that the rule would bring most of an
ordinary author's viewers the screen size while they look, which is recorded as a known issue
rather than dropped. They were checked by breaking the rule: with every phone that got the post
treated as a seed and no seed fetch ever starting, both fail (3,996 seed fetches for 141 phones
from the author; 0 viewers served while looking with the rule on). With seeds allowed past the
limit of four, the cost guard fails (7 served at once).

`thumbsCostNoExtraFetches` checks a premise of the model (`thumbsTravelWithThePost`), which the
real phones are held to by `PhotoScenarios.thumbsArriveWithTheForwardedPost`. With the premise
switched off it counts 999 and 989 separate fetches.

### What the photo model leaves out

- A push waking a sleeping candidate. A request to a sleeping phone opens a Link, which the hub
  pushes; the library does not act on a pushed link request, but the push may wake the app in time
  for a later attempt. If it does, the "while looking" column is too low. This has to be measured
  on devices before the second finding is taken as what people will see. It matters more now:
  the seed rule only pays if a viewer can reach a seed that holds the screen size, and in the
  model a closed seed can never be reached.
- A push waking a seed. In the model a seed's phone gets the post, and so fetches, only while its
  app is open: at the post if it is open then, otherwise at its next open (the push waits in its
  inbox). That matches the spec ("a seed whose app is not running when the post arrives fetches
  nothing until it opens the app"). If the real push wake (20 seconds) lets a closed seed pull the
  post and fetch the screen size while the author's phone is still open, more seeds would hold it
  than here; it would not make them open when viewers look.
- The author's 30-second hold after posting (see "The model").
- A seed fetch waiting behind fetches for posts on screen or opened photos: one post at a time.
- Seeds' cache: a seed that never looks keeps the screen size until the 500 MB budget drops it,
  which the model does not reach.
- A transfer cut off when either phone closes; real transfer time (a screen size of 300,000 bytes
  over a slow link takes longer than 2 seconds, which raises how many are being served at once).
- A viewer who scrolls past before the fetch starts; the full size; more than one photo in a post;
  the screen sizes fetched ahead for the next two posts.
- Members who looked earlier and whose cache has since dropped the photo.
- Everything the spread model leaves out, above.

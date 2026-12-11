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

### The table

Three days after the post. Print it again with `SPREAD_REPORT=1 swift test --filter
publishPhotoTable` (about 6 minutes).

| Members | Group | Author's phone | Runs | Viewers | Got it while looking | Got it within 3 days | Served by the author | Asked the author | Median wait | 95th percentile wait | Author's busiest minute: served | asked | Author said busy |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 100 | busy | as any member's | 40 | 2,026 | 5.9% | 61.0% | 32.2% | 32.2% | 26.9 h | 54.1 h | 5 | 6 | 1 |
| 100 | busy | always on | 40 | 2,026 | 100.0% | 100.0% | 88.6% | 88.6% | 2 s | 2 s | 3 | 3 | 0 |
| 100 | quiet | as any member's | 40 | 1,996 | 1.3% | 3.9% | 3.5% | 3.5% | 11.6 h | 48.3 h | 3 | 3 | 0 |
| 100 | quiet | always on | 40 | 1,996 | 100.0% | 100.0% | 94.5% | 94.5% | 2 s | 2 s | 2 | 2 | 0 |
| 1,000 | busy | as any member's | 4 | 2,047 | 6.0% | 56.1% | 28.0% | 28.3% | 26.2 h | 53.4 h | 14 | 32 | 195 |
| 1,000 | busy | always on | 4 | 2,047 | 100.0% | 100.0% | 76.7% | 76.7% | 2 s | 2 s | 6 | 6 | 0 |
| 1,000 | quiet | as any member's | 4 | 2,032 | 1.3% | 3.2% | 2.5% | 2.5% | 10.6 h | 45.0 h | 5 | 6 | 1 |
| 1,000 | quiet | always on | 4 | 2,032 | 100.0% | 100.0% | 79.8% | 79.8% | 2 s | 2 s | 5 | 5 | 0 |
| 10,000 | busy | as any member's | 1 | 5,005 | 6.6% | 32.0% | 10.3% | 22.2% | 28.2 h | 54.8 h | 38 | 326 | 3,266 |
| 10,000 | busy | always on | 1 | 5,005 | 100.0% | 100.0% | 66.0% | 66.0% | 2 s | 2 s | 25 | 26 | 2 |
| 10,000 | quiet | as any member's | 1 | 4,982 | 0.8% | 2.7% | 2.2% | 2.7% | 16.2 h | 43.7 h | 17 | 79 | 207 |
| 10,000 | quiet | always on | 1 | 4,982 | 100.0% | 100.0% | 70.9% | 70.9% | 2 s | 2 s | 15 | 15 | 1 |

"Viewers" is summed over the runs. The shares are of viewers. The waits are over the viewers who
got it.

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

### The guards in the normal suite

| Guard | Requirement | Measured |
|---|---|---|
| `thumbsCostNoExtraFetches` | 1,000 members, busy and quiet: no thumbnail fetched on its own, and the post reached at least 95% | 0 and 0; the post reached 100% and 99% |
| `theAuthorIsNeverAskedByMoreThanHalfTheViewersAtAThousand`, author's phone as any member's | busy 1,000, 4 runs: at most half the viewers ask the author | 34.0% (675 of 1,988) |
| the same, author's phone always on | everyone gets it; nobody is served by the author while another candidate could serve; at least 300 are served by others; at most half ask the author | all 1,988 got it; 0; 436; **78.1% (1,552 of 1,988): fails, recorded as a known issue** |

The first row of the author guard is the plan's figure. It holds, but not because of whom a phone
asks first: with the order of asking inverted in `BlobRules.candidates` it still measures 35.5%,
because an author's phone that is open 2% of the day is rarely found by anyone. The always-on rows
are the ones that depend on the order, and they fail when it is inverted (436 served needlessly by
the author, 0 by others). The last figure fails as the code stands. It was not loosened: it is
wrapped in `withKnownIssue` with the reason, and the remedy (the spec's next step: seeds fetch the
screen size when they receive the post, so that the phones asked first can serve) is a design
decision.

`thumbsCostNoExtraFetches` checks a premise of the model (`thumbsTravelWithThePost`), which the
real phones are held to by `PhotoScenarios.thumbsArriveWithTheForwardedPost`. With the premise
switched off it counts 999 and 989 separate fetches.

### What the photo model leaves out

- A push waking a sleeping candidate. A request to a sleeping phone opens a Link, which the hub
  pushes; the library does not act on a pushed link request, but the push may wake the app in time
  for a later attempt. If it does, the "while looking" column is too low. This has to be measured
  on devices before the second finding is taken as what people will see.
- A transfer cut off when either phone closes; real transfer time (a screen size of 300,000 bytes
  over a slow link takes longer than 2 seconds, which raises how many are being served at once).
- A viewer who scrolls past before the fetch starts; the full size; more than one photo in a post;
  the screen sizes fetched ahead for the next two posts.
- Members who looked earlier and whose cache has since dropped the photo.
- Everything the spread model leaves out, above.

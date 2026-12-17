# Event scenarios

"I can post an event; people answer 'I'm going' or 'Can't go' and everyone who can see it sees the
same answers; if the host changes or cancels it, every phone ends on the same details and the
people going are told."

Method: `ReTiCA/docs/testing-philosophy.md`. Spec: `docs/superpowers/specs/2026-12-17-events-design.md`
("Testing", "Limits to accept"). Plan: `docs/superpowers/plans/2026-12-17-13-events.md` ("Review
focus", step 3).

Tests: `Packages/SocialKernel/Tests/SocialFeaturesTests/EventScenarios.swift` (whole phones), plus
one event row each in `HiddenWordScenarios` and `BlockScenarios`. Below them: `EventFoldTests`,
`AuthorizationTests` (kernel), `EventJudgeTests`, `EventNotifySnapshotTests` (notify),
`EventFeatureTests` (reducers).

## The harness

`AppWorld` (see `post-scenarios.md`): one real `AppFeature` store per phone over a real in-memory
record store, outbox, block list and paging store, on the in-memory fabric with one shared clock.
A phone is driven only by the actions its screens send: the composer's "Event" form
(`postEvent`), a card's "I'm going" / "Can't go" in the feed, on the group page or on the post's
page (`answer`, `answerOnGroupPage`, `answerOnPostPage`, the Public question answered through its
own alert), the host's "Edit event" and "Cancel event" with their confirmations (`editEvent`,
`cancelEvent`), and "Delete post". Assertions read what the person sees: the card's event
(`FeedItem.event`: details, cancelled, who is going, who can't, my answer, "changed since I said
I'm going"), "Coming up" (`FeedFeature.State.upcoming(now:calendar:)`, the same call the view makes
inside its `TimelineView`), and the notification.

New for events:

- Every phone has its OWN calendar (`\.calendar`, UTC unless the scenario puts it in Tokyo or
  London) and its OWN app storage (`\.defaultAppStorage`, an in-memory suite). Both survive
  `relaunch`. The Public-answer "yes" lives in app storage, so a shared suite would let one phone's
  yes silence another's question.
- A notification is what the shipped `NotifyJudge` returns for the packet the mesh would send
  (inline when `InMemoryFabric.travelsInline` says it fits, else a nudge), judged against a snapshot
  the phone actually wrote (`AppPhone.notification(for:)`), in the phone's time zone, en_GB. For a
  change or a cancellation it is judged twice: against the snapshot written before the change
  reached the app (a push arriving first) and against the newest one (the app took it in first).
- A hand-delivered record (`AppPhone.receive`) is how a scenario controls arrival order: the phone
  is off the air, so the fabric delivers nothing else, and the records reach its sync layer in the
  order given.
- Forged changes are signed with the forger's own key and handed to their sync layer
  (`.sync(.publish)`), as another app would send them.

### What the harness does not model

A pass says nothing about these.

- The views: the event block, the form, the names list, the "Coming up" row and list, and the
  `TimelineView` that ends an event on screen. The scenarios call the same state functions the
  views call; the views themselves are the screens lane and the simulator check (plan step 4).
- "Add to Calendar" (`EKEventEditViewController`).
- The notification service extension process. The judge and the snapshot are the shipped ones;
  the extension's own reading of the file is covered by `NotifySnapshotTests`.
- Clock skew between phones, and a phone's time zone or clock changing while the app runs. Each
  phone has one fixed zone; the wall clock is shared.
- The live mesh, real hub timing, radio loss (`AppWorld`'s header).
- The snapshot being stale when an event ends with the app idle: the app rewrites the snapshot only
  when its state changes, and the harness does the same, so it can only show the rewrite.

## The matrix

Dimensions, from the spec's Testing section: the audience (Friends, private group, public group,
large public group, Public); what happens (posted, going, can't go, answer changed, answer taken
back, time changed, cancelled, deleted); where the other phone is (online, offline then back,
after a restart). Then order of arrival, both sides of "over", and the guards.

Phones: Ada hosts; Bob and Cal are her friends and, where there is a group, members; the large
public group (shrunk limits, `shrunkSpreadLimits()`: large above 4) adds the strangers Dan, Eve
and Fay. "Other phone": Bob for Ada's steps, Ada for Bob's and Cal's.

### 1. Audience × what happens × where the other phone is

One scenario per audience and absence walks the whole life of an event, asserting every phone at
every step: `anEventFromPostedToDeletedEndsTheSameOnEveryPhone` (5 audiences × 3 absences = 15
cases). In "offline then back" each step first checks the other phone has NOT got it yet (so the
fault is real), then brings it back. In "restart" both sides quit and reopen after each step.

| Step | Every phone shows | Banner (Bob's own snapshot) | Other checks |
|---|---|---|---|
| posted | the event, no answers; in "Coming up" | "Ada posted an event[ in Group]", "Potluck, <day and time>" | |
| Bob: I'm going | going = [Bob] | Ada: none (an answer is silent) | Public, public group, large public group: Bob is asked first (he says yes); Friends and private group: never; Bob's snapshot lists the event with Ada as host |
| Cal: Can't go | going [Bob], can't go [Cal] | none | the same three: Cal's phone asks too (the yes is per device) |
| Bob changes to Can't go | going [], can't go [Cal, Bob] | none | never asked again, also after a restart |
| Bob takes it back | can't go [Cal]; Bob's answer none | none | Bob's snapshot no longer lists it |
| Bob going again | going [Bob] | none | |
| time and place changed | the new details; "changed" on Bob only (not the host, not Cal) | Bob: "Ada changed Potluck", "<new time>, Church hall", before and after his app took it in; Cal: silent | |
| cancelled | cancelled, details kept; not in "Coming up" | Bob: "Ada cancelled Potluck", "<time>", before and after (ruling: a cancelled event stays in `going` until over); Cal: silent | the host has no Edit / Cancel any more; a later answer is refused |
| deleted | gone from every feed and "Coming up" | none | Bob's snapshot no longer lists it |

Cells: every row × Friends, private group, public group, large public group, Public × online,
offline then back, restart. None empty.

The other side of "deleted": deleting an event people are going to that is NOT cancelled. The
dialog is "Delete this event?" (it suggests cancelling); "Delete" still removes it from every phone
without a word, and it leaves Bob's banner list:
`deletingAnEventPeopleAreGoingToSuggestsCancellingAndStillDeletes` (Friends; the dialog is the
same reducer in every audience, and deletion of a post per audience is `PostScenarios`).

n/a cells: none. In the large public group each step also lets reconciliation run (5 minutes), and
the strangers Dan, Eve and Fay are checked like everyone else. A stranger answering a Public event
is a gap (below).

### 2. Arrival order (review focus 1)

`changesArrivingInAnyOrderEndOnTheSameDetailsEverywhere`, 5 audiences × 3 orders. Bob is off the
air; Ada posts, changes it, changes it again (the second change drops the end time); the records
reach Bob's app by hand in the order below. Every phone must end on the second change's details,
before and after Bob comes back.

| Order | Cases |
|---|---|
| change 1, event, change 2 (a change before its event) | 5 audiences |
| event, change 2, change 1 (two changes out of order) | 5 audiences |
| change 2, change 1, event (both) | 5 audiences |

`aCancellationArrivingFirstStaysCancelled` (Friends, private group, Public): change, then cancel;
they arrive cancel, change, event. Cancelled for good, on the cancel's details. Large and small
public group: none (n/a reason: the fold is the same function over the same stored set; the group
kinds differ only in who may store the record, which the first row of this section crosses with
every audience).

### 3. "Changed since I said I'm going" by when the change reached me (ruling c)

`aChangeIsFlaggedWhenItReachesMeAfterMyAnswer` (Friends):

| Case | Flag |
|---|---|
| Ada changes it while Bob is off the air; Bob taps "I'm going" on the old details; he comes back | on |
| the change reaches Bob first; then he taps "I'm going" | off |

### 4. Both sides of "over" (review focus 4 and 5)

`anEventIsOpenUntilItIsOverOnEachPhonesOwnClock` (with an end; with none). Ada is in UTC, Bob in
Tokyo. At one second before each phone's own "over": in "Coming up", an answer is sent, the
snapshot lists it. At the moment: gone from "Coming up" with no relaunch, an answer is refused and
nothing is sent.

Review focus 5 ("an event leaves Coming up at its end with the app open") is proven at STATE
level only: the scenarios call `FeedFeature.State.upcoming(now:calendar:)` with the moved clock,
the same function the row calls. Whether the `TimelineView` actually redraws at that moment is not
tested; it stays a gap (below).

| Event | Ada (UTC) over at | Bob (Tokyo) over at |
|---|---|---|
| Sat 20:00 to 23:00 UTC | Sat 23:00 UTC | Sat 23:00 UTC |
| Sat 20:00 UTC, no end | Sun 00:00 UTC | Mon 00:00 Tokyo = Sun 15:00 UTC (and still open at Ada's line) |

`anEventOnTheDayTheClocksChangeReadsAndEndsByTheReadersClock`: Sun 28 Mar 2027 10:00 UTC, no end.
A London phone's banner reads 11:00 and the event is over at Mon 00:00 BST (Sun 23:00 UTC); a UTC
phone reads 10:00 and it is over at Mon 00:00 UTC. One second either side of each line.

### 5. Answering from each place

| Place | Test |
|---|---|
| feed card | every scenario above |
| group page card, private group (no question there) | `answersFromTheFeedTheGroupPageAndThePostPageAreTheSame` |
| group page card and post page in a PUBLIC group (since b973ff8 they ask first, with the same remembered yes) | gap: the helpers say yes if asked, but no scenario answers from those two places in a public group; `EventFeatureTests` covers the reducers |
| the post's page | same |
| profile card | n/a: profile cards have no buttons (`ProfileFeature` unchanged, features lane) |
| Public question answered No | nothing sent; asked again next time: `sayingNoToThePublicQuestionSendsNothing` |

### 6. Accepted limit: too long for one packet (decision d)

`aLongEventOrChangeArrivesWithoutItsBannerAndStillShows` (Friends): an 80-character title and a
120-character place.

| Record | Fits one packet | Banner | Shown |
|---|---|---|---|
| the event | no | "Ada posted", empty body (a nudge carries no event) | yes, once pulled |
| a change to it, Bob going | no | none (a nudge names no post) | yes, once pulled; flagged changed |

### 7. Who hears first in a large public group

`inALargeGroupAnswersReachTheHostAndChangesReachThoseGoingFirst`: with two people going (the shrunk
limit seeds two), each answer is on the host's phone before any reconciliation, the change is on
both phones going before any reconciliation, the host sends at most its two seeds, and the strangers
have it after reconciliation.

### 8. Hidden words, blocking (rows in their own suites)

| Case | Test |
|---|---|
| hidden word in an event's title / place, Friends, Public, group: not in the feed or "Coming up", no banner; a change bringing the word into an event I am going to hides it, silently; removing the word brings both back and the change would banner | `HiddenWordScenarios.anEventWithAHiddenWordInItsTitleOrPlaceIsNowhereAndSilent` (3 × 2) |
| a blocked co-member (or member of my group) going, then can't go, on Cal's event: out of my count at once, never named, Cal sees both; on unblock his latest answer shows (KNOWN ISSUE 1: only after a pull to refresh) | `BlockScenarios.aBlockedPersonIsNeitherCountedNorNamedOnAnEvent` (coMember, groupMember) |
| the same on Cal's Friends and on Cal's Public event, where Bob and I are both Cal's friends and strangers to each other; KNOWN ISSUE 1 here too | `BlockScenarios.aBlockedStrangerIsNeitherCountedNorNamedOnAFriendsOrPublicEvent` (Friends, Public) |
| a blocked host: their event leaves my feed and "Coming up"; their change is silent for me though I was going; Cal, going, is told | `BlockScenarios.aBlockedHostsEventLeavesAndTheirChangeIsSilent` |

No row for blocking a FRIEND of mine on my own Friends or Public event: blocking a friend unfriends
them first (`block-scenarios.md`), so they no longer hold my Friends circle and their answer is
refused on arrival like any non-member's; on my Public event their records are dropped by the block
itself, the same path as the stranger row. A blocked host in Friends or Public: the host's posts are
filtered by author whatever the scope (`FeedFeature.State.refold`), covered by the group row.

### 9. Guards

| Guard | Bound | Test |
|---|---|---|
| only the host changes or cancels | another person's app offers neither. A change and a cancellation Bob signs and sends straight to every other phone over his own mesh client (as his own software could, past his app's checks; the test asserts they left his phone) change nothing on any phone and are silent for Cal, who is going. In Friends and Public every receiving phone refuses them on arrival (`Authorization.mayWrite`: `eventEdit` is owner-only there); in the private, public and large public group every receiving phone STORES them (any member may write) and the feed fold ignores them (a change counts only from the post's author). The host's own change, judged against the same snapshot, would banner | `nobodyButTheHostCanChangeOrCancel` (5 audiences) |
| a blocked person neither counted nor named | section 8 | `BlockScenarios` |
| one "going" costs what a reaction costs | outside the large group: equal deliveries for Bob's reaction and Bob's "going", one to each other phone that sees the event, no pulls; large group: the answerer sends the same as for its reaction and at most its 2 seeds, every other phone forwards at most 1, and pulls over the window (two settles and one 5-minute reconciliation interval) stay within reconciliation's own: at most 6 phones × 3 peers × 2 rounds = 36, the same bound checked for the reaction (a loose bound: it catches an answer that sets phones catching up, not one extra pull) | `costGuardOneGoingCostsWhatAReactionCosts` (5 audiences) |
| a change in a large group | the host sends at most its 2 seeds | section 7 |

## Checked against broken code (2026-12-17)

One batch of mutations in the shipped code, reverted from copies afterwards (no `MUTATION` marker
left). Every new case failed: 15/15 lifecycle, 15/15 arrival order, 3/3 cancellation first, 2/2
over, the clock-change case, 2/2 flag, answering from each place, the Public "No", the long event,
the large group's first wave, 5/5 host-only, 5/5 cost, the delete dialog, 6/6 hidden-word and 3/3
block cases.

| Mutation | Where |
|---|---|
| the earliest answer per person wins, not the latest (also reactions) | `FeedFold.latestPerAuthor` |
| changes applied newest first, so the earliest change's details win | `FeedFold.items` |
| a change that reached the phone before its event is ignored | `FeedFold.items` (`counts`) |
| "changed since my answer" inverted | `FeedFold.items` |
| hidden words not looked for in the title and place | `FeedFold.hiding` |
| "over" with no end is start of day + 86,400 s (ignores a clock change) | `EventDetails.over(in:)` |
| an event is still open at the moment it is over | `EventAnswering.isOpen` |
| the Public question never asked | `EventAnswering.answer` |
| anyone is the host on the post page | `PostDetailFeature.State.isHost` |
| the delete dialog never suggests cancelling | `PostDetailFeature.othersGoing` |
| a blocked person's posts, answers and changes are not filtered out | `FeedFeature.State.refold` |
| an answer is sent twice | `FeedFeature.publishAnswer` |
| answers and changes in a large group go to every participant, not the seeds | `Spread.seeds` |

Fix round (after review), two more batches, each reverted from copies:

| Mutation | Where | Failed |
|---|---|---|
| N1: a change counts from anyone, not only the post's author | `FeedFold` (the change filter) | `nobodyButTheHostCanChangeOrCancel` private, public and large public group: the forged cancel cancels it |
| N2: no write check for `eventEdit` | `Authorization.mayWrite` | `nobodyButTheHostCanChangeOrCancel` Friends and Public: the forged records are stored on arrival |
| P1: a cancelled event still takes answers | `EventAnswering.isOpen` | lifecycle 15/15: an answer is sent after the cancel |
| P2: a blocked person's records are not filtered out | `FeedFeature.State.refold` | `aBlockedStrangerIsNeitherCountedNorNamedOnAFriendsOrPublicEvent` 2/2 |

N1 and N2 together made all 5 host-only cases fail. Before the fix, that test sent the forged
records through Bob's own `SyncFeature.publish`, whose write check kept them on his phone in Friends
and Public, so the receiving side was never exercised there. The pulls bound in the large group's
cost guard has no mutation of its own (no single change makes an answer cause pulls); it is a
guard, not a proof.

Two of the mutated runs nearly stopped (the test process at 0% CPU for minutes) and were killed;
the evidence above is from the runs that finished. The unmutated run then did the same, and
`swift-inspect dump-concurrency` showed why: the scenario was inside `TestClock.advance`, whose
`Task.megaYield` hops 20 times through `Task.detached(priority: .background)`, and the machine's
load average was about 344 (other sessions' builds), so background-priority work was starved. A
harness property, not a product hang: see Gaps.

## Known issues

Counted in every run of these suites (`withKnownIssue`).

1. **An answer given while blocked is lost on unblock until a refresh.**
   `BlockScenarios.aBlockedPersonIsNeitherCountedNorNamedOnAnEvent` (both cases) and
   `aBlockedStrangerIsNeitherCountedNorNamedOnAFriendsOrPublicEvent` (Friends, Public): 2 known
   issues per case, 8 in all. Bob is going; Ada blocks him; he taps "Can't go"; Ada unblocks him. Ada sees Bob as
   GOING (her count includes him) and not under "Can't go", until she pulls to refresh, which
   fetches his answer from Cal. Mechanism: the shipped `MeshClient.blocking` decorator
   (`BlockingMesh.swift`, incoming inline records by a blocked author) drops the answer on arrival,
   so on unblock the fold has only his answer from before the block. Checked against the real
   wiring: `AppWorld` uses the same decorator as `AppRuntime`. The same holds for any record a
   blocked person sends (a changed reaction, a comment), so it is not new with events, but an
   event shows a wrong answer rather than a missing one. Owner to decide: refetch the scopes I
   share with a person on unblock, or accept it.

## Gaps

What these scenarios do not cover, and limits accepted with their size.

- **The views.** The event block, the form, "12 going" and the names list, "Coming up" and its
  `TimelineView`, the calendar sheet (and whether it asks for permission). Screens lane and the
  simulator check (plan step 4).
- **A stale banner list.** The snapshot is rewritten only when app state changes. An event that
  ends while the app is idle stays in `going` until the next rewrite, so a host's late change to an
  ended event can still banner. Accepted (notify lane). The scenarios only show the list after a
  rewrite.
- **A forged client changing a cancelled event.** A cancelled event stays in `going` until over
  (ruling), so a later non-cancelling change from the host would banner "changed". The host's app
  refuses to change a cancelled event; only a modified app can send one. Not scenario-tested.
- **Clock skew.** The latest answer and the latest change are by the sender's `issuedAt`. A phone
  whose clock runs ahead wins over later answers from correct phones. One shared wall clock here.
- **A time zone or clock change while the app runs**, and the London case for an event that has
  an end (n/a: an end is an absolute time).
- **"Changed since I said I'm going" and when I saw it.** The flag uses when the change reached
  this phone, not when I looked. A change that reached the phone before my answer, unseen, does not
  flag (`aChangeIsFlaggedWhenItReachesMeAfterMyAnswer(reachesMeAfter: false)` asserts exactly that
  rule). A move from A to B and back to A after my answer flags (kernel ruling); not covered by a
  whole-phone scenario.
- **More people going than a large group's seeds.** The first-wave test has two people going and
  the shrunk limit seeds two. With three or more going, those past the seeds get a change by
  forwarding or reconciliation; covered only by the lifecycle's reconciliation, not timed.
- **"In a large public group the count can differ between phones for a while"** (accepted limit):
  asserted only after reconciliation (5 minutes); how long it differs is not bounded here.
- **Cost of changing one's mind and of a change outside the large group.** The cost guard bounds
  one "going"; each later answer is one more record of the same cost (not asserted). A change in a
  small audience goes to every member (not asserted); in the large group the host sends at most its
  seeds (asserted).
- **A stranger answering a Public event** (someone who fetched Ada's log, not her friend). Answers
  on Public posts in general are `PublicAnswerScenarios.aStrangersAnswerReachesMeAndWhoeverFetchesMyPosts`;
  not repeated for events.
- **Hidden words in a cancellation banner**: the judge checks the title the snapshot holds; covered
  by `EventJudgeTests`, not by a whole-phone scenario.
- **The version on phones today** cannot read an event at all (spec, "Limits to accept"); nothing
  here runs the old build.
- **`AppWorld` under heavy load.** Every settle step advances the `TestClock`, whose `megaYield`
  runs on background-priority detached tasks. On a machine with a load average in the hundreds
  these are starved and a scenario can take many times longer than usual (above). This affects
  every `AppWorld` suite, and may be part of why the timing-sensitive tests flake under load. Run
  the scenarios on a quiet machine, or set `TASK_MEGA_YIELD_COUNT` lower; not changed here.
- **Run time.** The lifecycle reconciles every minute (not 5) and once per step (not twice in the
  offline and restart cases). The three large-group cases now take 432 five-second clock steps of
  reconciliation, down from 3,096 (−86%); settles are unchanged. Wall time depends heavily on load,
  so the two sets of numbers aren't a clean comparison. Before: 532 s alone (first run), 168 s inside
  a quiet whole-target run. After: 337 s alone at a load average of about 130, and 119 s in a
  filtered run of 25 tests.

# Photo scenarios

What the photo scenarios cover, what they do not, and what they found. Method:
`ReTiCA/docs/testing-philosophy.md`. Plan: `docs/superpowers/plans/2026-12-10-11-photos.md`, Task 6.
Spec: `docs/superpowers/specs/2026-12-10-photos-design.md`. Tests:
`Packages/SocialKernel/Tests/SocialFeaturesTests/PhotoScenarios.swift` (whole phones over `AppWorld`).
The rules one at a time are in `MediaTests`, `BlobRulesTests`, `PhotoEncoderTests`, `BlobStoreTests`,
`MeshWorldTests`, `InMemoryFabricTests`, `SyncFeatureTests`, `MediaFeatureTests`,
`ComposerFeatureTests`, `FeedFoldTests`, `AppFeatureTests` and `PhotoLayoutTests`. The sizes above a
dozen phones are the simulation's: `docs/testing/spread-limits.md`, "Photos".

## The promise

> A photo I post shows on the phone of everyone who may read the post, and of nobody else: a blur at
> once, a thumbnail with the post, the screen size when it is on screen, the full size when opened,
> each from whoever holds it; nothing larger than what is looked at is fetched, and a photo taken
> back is gone.

## The harness

`AppWorld`, as for the other scenario files (see `friend-scenarios.md`): one real `AppFeature` store
per phone (composer, sync, feed, media, wired as shipped) over a real in-memory SQLite `RecordStore`,
outbox and block list, the in-memory fabric, one shared `TestClock` and wall clock. Phones are driven
through what their screens send: the composer's "Add photos" and Post, the feed reporting which posts
are on screen, a tap on a photo, the retry mark, Delete post, Block and Unblock, locking the phone.

Added for this file:

- `AppWorld(limits:media:)`: every phone reads these photo limits (`\.mediaLimits`);
  `phone(_:media:)` gives one phone its own. The scenarios use the standard numbers except
  **`authorFirstUpTo` 4** (for 64) and, where a row says so, a small cache budget.
- Each phone has its own in-memory `BlobStore` and its own `PhotoReader`, kept across `relaunch`.
- `Picture` and a fake `PhotoEncoder`: a picked file names the byte count of each tier (200, 2,000
  and 5,000 bytes unless a row says otherwise) and becomes made-up bytes of those counts. Nothing is
  a real image.
- `post(photos:text:to:)`, `scrollTo(_:)`, `open(photo:of:)`, `tapRetry(of:)`.
- `shownTier(of:photo:)`: what the photo tile would draw, by the views' own rule
  (`PhotoTiers.choose` over the app's `media` state, in the viewer when it is open on that photo),
  with the bytes read back through the phone's `PhotoReader`, counted and hashed. `"placeholder"`,
  `"thumb"`, `"screen"`, `"full"`; nil when no screen shows the photo; `"unreadable"` when the app
  says it holds bytes that are not there.
- `lockPhone()` / `unlockPhone()` and `PhoneRadio`: a copy of the app target's `MeshHost` logic
  (`setActive`, `holdAfterPhotoPost`, `stopIfIdle` in `ReticaSocial/AppRuntime.swift`) on the shared
  clock. The phone leaves the fabric when locked, unless the real `AppFeature` emitted
  `media(.delegate(.holdForPhotoPost))`, in which case it leaves `postHold` after that.
- `ask(_:for:of:)`: one phone asks another for a blob directly, as someone with their own software
  could (no screen can ask for a photo of a post it does not show).
- `BlobReadGate`: a phone's reads of photo bytes wait while it is closed (a slow disk), so answers
  take time and "how many at once" can be counted.
- `settle()` also waits for photo fetches and stored blobs to stop changing.

### What the harness does not model

A pass says nothing about these.

- **The time a blob takes on the wire, and a transfer failing part-way.** The fabric hands bytes
  over at once. "At once" in row 21 counts answers being worked out on the author's phone, not
  transfers on the wire; the live runtime's own limit on sends (`MeshRuntime(maxBlobSends:)`) is not
  run here.
- **`MeshHost`, iOS background time and the push hub.** `lockPhone()` proves the app asks for the
  hold when a photo post is published (and not for a text post), and that a reader who is online or
  wakes inside the hold then gets the post and thumbnail. It does not prove that `MeshHost` keeps the
  mesh running, that iOS grants 30 seconds, or that the hub wakes a sleeping reader in time. A push
  waking the locked author's phone for a reader's request is not modelled either: after the hold the
  author is simply unreachable.
- **Real JPEG encoding and decoding.** `PhotoEncoderTests` covers the encoder; nothing decodes an
  image on a device here.
- **The views.** What is drawn is computed with the function the views call, not by rendering.
- **An unidentified blob requester** (the fabric always identifies the caller):
  `MediaFeatureTests.anUnidentifiedRequesterGetsPublicPhotosOnly`.
- The live mesh (paths, announces, Link timing), clock skew, more than a dozen phones.

## The matrix

Written before the tests. Rows are behaviours a person can state in one sentence. "Readers" is how
many people may read the post's scope against the shrunk limit of 4 (standing for 64).

| # | Scenario | Readers | Author is | Reader is | Holder asked | Relaunch | Boundary or special |
|---|---|---|---|---|---|---|---|
| 1 | `aFriendSeesPlaceholderThenThumbThenScreenThenFull` | 2 | awake | friend | author | no | the four stages |
| 2 | `scrollingPastNeverFetchesFull` | 2 | awake | friend | author | no | 4 posts: on screen, 2 below, 1 beyond (prefetch 2 / 3) |
| 3 | guard `aPostNeverOnScreenCostsOnlyItsThumbnail` | 2 | awake | friend | author | no | bytes from the fabric's counters |
| 4 | `aStrangerGetsNothingFromTheAuthorOrFromAnotherHolder` | 3 | awake | stranger; removed member; member | author; another reader | no | refusal same as "not held" |
| 5 | `aPublicPhotoIsSeenByAStrangerWhoOpensTheProfile` | public | awake | stranger | author | no | the other side of row 4 |
| 6 | `corruptBytesFromOneHolderAreRejectedAndTheNextServes` | 3 | awake, sends wrong bytes | member | author, then another reader | no | then every holder corrupt |
| 7 | `oversizeBytesAreRejected` | 3 | awake, offers too many bytes | member | author, then another reader | no | nothing transferred from the author |
| 8 | `theAuthorGoesOfflineAndASecondFriendGetsThePhotoFromTheFirst` (friends; group) | 3 | gone | friend who was asleep | the first friend | no | only tiers the first friend looked at |
| 9 | `aTierNobodyReachableHoldsShowsTheOneBelowWithARetryMark` (holder returns; tap) | 2 | gone, then back | friend | author | no | spec's known limit, one tier up |
| 10 | `iPostAndLockMyPhoneAndAnOnlineFriendAndAPushWokenFriendBothGetIt` (wakes at 10 s; 25 s) | 3 | locked within the hold | online; woken | author | no | inside the 30 s |
| 11 | `afterTheHoldALateReaderSeesNothingUntilIReturn` | 2 | locked, hold over (35 s) | woken late | author | no | outside the 30 s; the accepted limit |
| 12 | `aReaderWithThePostButNoTierSeesThePlaceholderUntilAHolderIsReachable` | 3 | gone, then back | friend who was asleep | a reader that kept nothing | no | spec's known limit |
| 13 | `aRetractedPostsPhotosDisappearAndAreRefused` | 3 | awake | member | author; another reader | no | the author's own files go too |
| 14 | `aRetractThatArrivesBeforeItsPostLeavesNoPhotosBehind` | 2 | awake | friend asleep for both | author | no | retract before post (lane gap) |
| 15 | `twoPostsShareAPhotoAndRetractingOneKeepsItForTheOther` | 3 | awake | member | author; another reader | no | Review Focus 5 |
| 16 | `aBlockedPersonsPhotosAreHiddenAndNotServedAndReturnOnUnblock` | 3 | gone | blocker; member asking the blocker | the blocker | no | no unblock action in media (lane gap) |
| 17 | `theCacheOverBudgetDropsFullFirstAndNeverMine` (at budget; one byte over) | 2 | awake | friend with a small cache | author | no | budget n and n + 1 |
| 18 | `photosSurviveARelaunchWithoutRefetching` | 3 | awake | friend | author | reader; author | before and after |
| 19 | `thumbsArriveWithTheForwardedPost` (4; 5 participants) | 4, 5 (public group) | awake | members | whoever sent the post | no | spread threshold n and n + 1 |
| 20 | `theAuthorIsAskedFirstAtFourReadersAndTheSourceAtFive` (4; 5) | 4, 5 | gone, then back | member who got the post from another | author; source | no | `authorFirstUpTo` n and n + 1 |
| 21 | guard `theAuthorNeverServesMoreThanFourAtOnce` | 7 | awake, slow disk | 6 members at once | author | no | 4 served, 2 told busy, all get it |
| 22 | `aTextPostBehavesExactlyAsBefore` | 2 | awake, then locked | friend | none | no | no `media` key, inline, no hold |
| 23 | `tenPhotosPostAndTheEleventhIsDropped` | 2 | awake | friend | author | no | 10 and 11 photos, picked and hand-signed |
| 24 | `anUnreadablePickIsDroppedAndASmallPhotoHasOneTier` | 2 | awake | friend | author | no | Review Focus 4 |
| 25 | `aTierSignedOverItsCapIsNeverFetched` (at the cap; one byte over) | 2 | awake | friend | author | no | tier cap n and n + 1 |
| 26 | `theGroupPageAndThePostPageFetchAsTheFeedDoes` | 3 | awake | member on the group's page; member on the post's page | author | no | the screens other than the feed |
| 27 | `afterALongSleepEveryThumbnailStillArrives` | 2 | awake | friend asleep through 6 posts of 10 photos | author | no | 60 thumbnails of 20,000 bytes against the 1,000,000-byte reply |
| 28 | `aPhotoPostedWithNoConnectionIsStillHeldForWhenItGoesOut` (**known issue**) | 2 | no connection when posting; locked 1 s after it returns | woken 5 s after the post went out | author | no | the hold counted from publishing, not from going out |

Rows 26 to 28 were added after the first run of rows 1 to 25, from reading what those rows left
out: the other screens, a reply too small for its thumbnails, and a post made with no connection.
28 test functions, 35 cases.

### Each boundary, both sides

| Boundary | One side | Other side |
|---|---|---|
| Readers 4 / 5 (`authorFirstUpTo`, for 64 / 65) | 20 (4), and every row with 2 or 3 readers | 20 (5), 21 (7) |
| Spread threshold 4 / 5 participants | 19 (4) | 19 (5) |
| Photos 10 / 11 | 23 (10 posted) | 23 (the 11th pick dropped; a hand-signed post of 11 shows as text) |
| A tier at its cap / one byte over | 25 (at) | 25 (over) |
| Cache at budget / one byte over | 17 (at) | 17 (over) |
| On screen / 2 below / beyond | 2, 3 | 2, 3 |
| Author awake / locked inside the hold / gone | awake: most | locked: 10; gone: 8, 9, 11, 12, 16, 20 |
| Reader woken inside / outside the hold | 10 (10 s, 25 s) | 11 (35 s) |
| Photo post / text post and the hold | 10, 11 | 22 |
| Reader a member / a stranger / unidentified | member: most | stranger: 4, 5; unidentified: none (see below) |
| Holder the author / another reader | author: most | another reader: 4, 6, 7, 8, 13, 15, 16, 20 |
| Honest holder / wrong bytes / too many bytes | most | 6; 7 |
| Before / after relaunch | most | 18 (reader, then author) |
| Live post / retracted | most | 13, 14, 15 |
| Retract after / before its post | 13 | 14 |
| Author not blocked / blocked / unblocked | most | 16 |
| Mine / someone else's, over budget | 17 | 17 |
| Private scope / public | most | 5, 19 |
| Feed / profile / group page / post page | 1 and most | 5; 26; 26 |
| Thumbnails fit one reply / do not | 23 (ten, with the post) | 27 (sixty) |
| Posted with a connection / without | 10, 11 | 28 (known issue) |

### Cells with no scenario ("none"), and why

- **Unidentified requester:** none. The fabric always identifies the caller.
  `MediaFeatureTests.anUnidentifiedRequesterGetsPublicPhotosOnly` covers the rule; the live path
  that leaves a requester unidentified is `MeshWorldTests.anUnidentifiedRequesterIsReportedAsNil`.
- **Exactly 30 s (readers at 29 s and 31 s):** none. The harness steps time 500 ms at a time and a
  pull takes a few real milliseconds between steps, so a reader waking one step before the hold ends
  would race the clock. Rows 10 and 11 put readers 5 s either side; row 10 also checks the radio
  itself is on the air at 29.5 s and off at 30 s.
- **A source smaller than 320 px, and metadata:** n/a here; the fake encoder makes bytes, not
  images. `PhotoEncoderTests`. Row 24 covers what the rest of the app does with a one-tier photo.
- **The 500 MB budget itself, 64 / 65 readers themselves, a 1,000,000-byte tier:** shrunk (rows 17,
  20) or left at small sizes; the numbers are read from `MediaLimits`, and
  `MeshWorldTests.aNineHundredKilobyteBlobArrivesWhole` moves a large blob over a live Link.
- **Stranger × relaunch, corrupt holder × relaunch, large group × retract:** none. Serving reads the
  stores, which a relaunch keeps (row 18 covers a relaunched author serving); a retract in a large
  group spreads as any record does (`public-group-scenarios.md`).
- **Thumbnail arriving in a reply for a post already retracted here:** none as a scenario; see the
  gaps.
- **`lostUnlessResent` (no hub):** none. No photo scenario runs in that mode.

## What the scenarios found

Rows 1 to 27 pass against the code as it stands. No production code was changed for this file.

### Known issue: a photo posted with no connection has no hold left when it goes out (row 28)

What a person would see: they post a photo in a tunnel, come out a minute later, see the post go
out, and lock the phone. A friend whose phone was asleep is woken by the push a few seconds later
and gets nothing, not the post and not the photo, until the author opens the app again. Had the
author posted with a connection and locked the phone, the same friend would have got both.

Cause: the 30 seconds are counted from publishing. `MediaFeature.want` sends `holdForPhotoPost`
when the post is stored (`postStored` with no source), and `MeshHost.holdAfterPhotoPost`
(`ReticaSocial/AppRuntime.swift`) sleeps from that moment. Nothing starts the count again when the
post first leaves the phone.

Not fixed: when the hold should start (when the post first reaches a peer, or when the connection
returns with a photo post still unsent) and for how long is a decision for the design. The
expectation is wrapped in `withKnownIssue` with this reason; the rest of the scenario (the friend
has the post once the author is back) is asserted as usual.

How sure: the scenario fails on `PhoneRadio`, the harness's copy of `MeshHost`, driven by the real
delegate action; `MeshHost` itself was read, not run. It has not been tried on a device.

### The lane gaps a person could notice

- **A retract that arrives before its post is not routed to media** (row 14). Nothing is left
  behind: when the post arrives, media reads the store before wanting its thumbnails and finds the
  retract, and the phone that answers the pull leaves the thumbnail out. No photo is kept and none
  is asked for.
- **Media has no unblock action** (row 16). None is needed for what a person sees: blocking deletes
  nothing, serving reads the block list each time, and the photos held show again and are served
  again after the unblock. What was not yet fetched is fetched when it is next on screen.

### From the simulation

In a large group whose phones are mostly asleep, most people who look at a photo see only its
thumbnail while they are looking, and an author's phone that stays on serves most of the group.
The figures, the guard that fails and what the model leaves out are in `spread-limits.md`,
"Photos".

## Three-step verification

a. All 28 scenarios pass (35 cases, 1 known issue), and the 3 simulation tests (1 known issue).

b. One batch of 23 mutations in the production code and one in the simulation, all applied at
once: every one of the 28 scenarios and both simulation guards failed.

| Mutation | Where | Scenarios whose assertion on it failed |
|---|---|---|
| serve without the read check | `MediaFeature.answer` | 4 |
| serve a blocked author's photo | `MediaFeature.answer` | 16 |
| serve a retracted post's photo | `MediaFeature.answer` | 13, 15 |
| store without the hash or size check, and the fabric checks neither | `MediaFeature.fetch`, `InMemoryFabric.fetchBlob` | 6, 7, 9 (tap) |
| fetch `full` for a post on screen | `MediaFeature.tier` | 1, 2, 3, 26 |
| no hold after posting | `MediaFeature.want` | 10, 11, 28 |
| thumbnails of an already retracted post are fetched | `MediaFeature.resolve` | 14 |
| what is held is not loaded at launch | `MediaFeature` `.start` | 18 |
| no limit on answers at once | `MediaFeature` `.start` | 21 |
| a post of more than ten photos is fetched for | `MediaFeature.resolve` | 23 |
| a tier's cap is not a cap (`!=` for `<=`) | `MediaFeature.tier` | 25 (both cases) |
| a reachable peer, and coming online, do not retry | `MediaFeature` | 8, 9 (holder returns), 12 |
| thumbnails not added to replies | `SyncFeature.withThumbs` | 1, 5, 8, 10, 19, 23, 27 |
| eviction ignores `mine` | `BlobRules.evictions` | 17 (both cases) |
| the author-first rule inverted | `BlobRules.candidates` | 20 (both cases); the simulation's always-on guard |
| a text post carries a `media` key | `PostBody.encode` | 22 |
| the composer takes any number of photos | `ComposerFeature` | 23 |
| an unreadable pick is dropped without a word | `ComposerFeature` | 24 |
| the group page does not report what is visible | `AppFeature` | 26 |
| a retract is not routed to media | `AppFeature` | 13 |
| thumbnails do not travel with the post (the model) | `SpreadSimulation.Config` | `thumbsCostNoExtraFetches` |

Two of these change what nearly every scenario sees (`full` on screen, and the cap). The batch was
therefore run a second time without those two, to read which assertions the others reach on their
own: row 2 then passes (it is about `full` only), row 25 fails only on its counts of what crossed (the thumbnail, fetched on its own), and every
other row fails on the assertion named above.

What the mutations showed about the tests themselves: the plan's author guard in the simulation
(at most half the viewers ask the author, with the author's phone as any member's) does not notice
the author-first rule being inverted (35.5% against 34.0%). The always-on half of that test was
added for that reason.

c. All mutations reverted (`git status` shows no file under `Sources/` changed); everything passes
again.

## Seeds fetch `screen` on receipt (added 2026-12-11)

Spec: "Seeds fetch `screen` on receipt" in the photos design. The promise:

> In a large public group, the first phones to get a photo post straight from its author also fetch
> its screen size without anyone looking, so a later viewer gets the screen size from one of them
> when the author is gone; no other phone fetches more than it did before, and the author's phone
> still serves at most 4 at once.

### Harness for these rows

- `seedSpreadLimits()`: **`largeAbove` 4** (for 64), **`maxSeeds` 2** (for 32), `membershipSeeds` 2,
  **`forwardSmall` 3**, so that every phone that is not a seed gets the post forwarded within the
  same second and none waits for a reconcile pull (which may come from the author and would make it
  a seed by the spec's rule). S6 raises `maxSeeds` to 4 so every member is a seed. S10 keeps
  `maxSeeds` at its standard 32 and shrinks only `largeAbove`; it steps the clock 5 minutes at a
  time (up to an hour) until Ada knows all 33 participants, since joins reach her by reconcile pulls.
- S7 and S8 give Bob one fetch slot (`maxServing` 1, `prefetchBelow` 0) and hold it busy with a
  slow read on Quinn's phone (`BlobReadGate.close(only:)`, new: the gate now holds only the named
  blobs, so other reads on that phone go through).
- The author's seeds are chosen by befriending: a post's interested people are its author's friends
  (`Interest.of`), and `Spread.seeds` takes them first. Ada befriends Bob and Cal, so they are her
  two seeds; Dan and Eve get the post forwarded by them. Each row checks that Ada sent exactly 2
  packets for the post.
- The 24-hour rows move the wall clock (`jumpWallClock`) between the post and the seeds waking, so
  the real 24 hours is the boundary, not a shrunk one; the exact millisecond is
  `SyncFeatureSeedTests`'.
- "Holds the screen size" reads the phone's own blob store; "asked" reads the fabric's blob
  requests. Nobody scrolls unless a row says so.

### The matrix

Written before the tests. P is the number of participants against the shrunk threshold of 4.

| # | Scenario | Group | P | Receiver got it from | Post | Expected | Boundary |
|---|---|---|---|---|---|---|---|
| S1 | `aSeedFetchesTheScreenSizeWithoutLooking` (4; 5) | public | 4, 5 | Ada (Bob, Cal); a seed (Dan, Eve at 5) | fresh | at 4 nobody asks for anything; at 5 Bob and Cal hold the screen size without scrolling, Dan and Eve hold only the thumbnail and asked for nothing | `largeAbove` n / n + 1; sender the author / a forwarder |
| S2 | `aPostOutsideAPublicGroupIsNotSeeded` (friends; private group) | Friends; private | 3; 5 | Ada | fresh | nobody asks for anything | open / closed circle; friends scope |
| S3 | my own post | public | 5 | (I wrote it) | fresh | n/a here: my own tiers are in my blob store from the composer, so no fetch can be seen whatever the rule says. `SyncFeatureSeedTests.myOwnPostIsNeverSeeded` | author is me / not |
| S4 | `aPostPulledFromItsAuthorIsSeededOnlyWithinADay` (24 h − 10 s; 24 h + 1 s) | public | 5 | Ada, after the seeds slept | 24 h − 10 s; 24 h + 1 s old | under: Bob holds the screen size; over: he asks for nothing | `forwardMaxAgeMilliseconds` either side |
| S5 | `aRetractedPostIsNotSeeded` | public | 5 | Ada, after everyone slept through two posts and the retract of one | retracted; live (control) | nobody asks for anything of the retracted one or holds its screen size; Bob and Cal hold the live one's screen size | live / retracted |
| S6 | `aBlockedAuthorsPostIsNotSeeded` | public | 5 | (Bob blocked Ada; `maxSeeds` 4) | fresh | Bob fetches no screen size of hers and asks for nothing at all (the second: known issue, below); Cal, the other seed, holds the screen size | author blocked / not |
| S7 | `aSeedFetchSurvivesScrollingAwayWhileAVisibleOnlyFetchIsDropped` | public + Friends | 5 | Ada | fresh | Bob's one fetch slot is busy; a seed want and a want for a Friends post on screen both wait; he scrolls both away: the seed want is fetched, the other is never asked for | seed / visible-only want, off screen |
| S8 | `aVisiblePostIsFetchedAheadOfQueuedSeedFetches` | public + Friends | 5 | Ada | fresh | two seed wants wait; a Friends post comes on screen: its screen size is asked for before either seed fetch | queue order |
| S9 | `aLaterViewerGetsTheScreenSizeFromASeedWhileTheAuthorIsAway` (seedFetch on; off) | public | 5 | a seed (Dan) | fresh | on: Ada goes offline, Dan scrolls to it and gets the screen size from Bob or Cal, nothing from Ada; off: Bob and Cal hold no screen size, Dan sees the thumbnail with the retry mark | `MediaLimits.seedFetch` on / off; the point of the feature |
| S10 | guard `thirtyTwoSeedsAskTheAuthorTogether` | public | 33 | Ada (all 32 are seeds) | fresh | Ada never answers more than 4 at once (slow disk); every request to Ada is counted and bounded by 32 × 4 (a walk and three busy waits each); how many of the 32 hold the screen size afterwards is asserted and written down below | `maxServing` 4 against 32 askers |
| 19 | `thumbsArriveWithTheForwardedPost` (changed) | public | 4; 5 | | | every phone holds the thumbnail and shows it, or at 5 a seed shows the screen size; no thumbnail is fetched on its own (was: shows the thumbnail, no blob request at all; at 5 the seeds now fetch `screen` by design) | |

### Each boundary, both sides

| Boundary | One side | Other side |
|---|---|---|
| Participants 4 / 5 (`largeAbove`, for 64 / 65) | S1 (4) | S1 (5); 64 / 65 themselves: `SyncFeatureSeedTests` |
| Sender is the author / a forwarder | S1 (Bob, Cal) | S1 (Dan, Eve) |
| Open circle / Friends / private group | S1 | S2 |
| Issued 24 h ago or less / more | S4 (under) | S4 (over); exact ms: `SyncFeatureSeedTests` |
| Author someone else / me | S1 | S3 (n/a, unit) |
| `seedFetch` on / off | S9 (on) | S9 (off) |
| Live / retracted | S1 | S5 |
| Author not blocked / blocked | S1, S6 (Cal) | S6 (Bob) |
| Seed want / visible-only want, scrolled away | S7 (seed kept) | S7 (visible-only dropped) |
| Visible want / seed want, in the queue | S8 | S8 |
| Author reachable / away, for a later viewer | S1 | S9 |
| 4 askers / 32 at once | row 21 (6 at once, private) | S10 |

### Cells with no scenario ("none"), and why

- **A seed whose app is not running:** none. It fetches nothing until it opens the app and sees the
  post, as before (the spec's "Not covered"); S4 has seeds that sleep and wake, which is the same
  path once the app runs.
- **A seed's fetch failing and retried:** none here. The retry rules are unchanged and shared
  (`MediaFeatureTests`, rows 8, 9).
- **The cache filling with seeded photos:** none. Eviction is unchanged; a seeded blob is someone
  else's and counts against the budget like any other (row 17 covers the rule).
- **More than 33 phones:** the simulation (`spread-limits.md`, owned by another lane).
- **A closed circle above 64 at unit level:** n/a. `CircleBook.maxMembers` is 64, so a closed
  roster can never be above the threshold; S2's private group covers "closed" whole-phone.

### Unit tests for the same rule

- `SyncFeatureSeedTests`: seeded at 65 and not at 64 participants; not when forwarded; a pulled post
  exactly 24 h old is seeded and one 1 ms older is not; a text post and a duplicate are not; my own
  post (published, or echoed back to me) is not.
- `AppFeatureTests.aSeededPhotoPostReachesMedia`.
- `MediaFeatureTests` (Seeding): only `screen` of each photo is asked for, from the author first,
  held refs linked; nothing when `seedFetch` is off, the post is retracted (reported, or in the
  store) or its author is blocked, with an unblocked control; a seed want is not dropped off screen
  while a visible-only one is; visible, opened and thumbnail wants go ahead of queued seeds and a
  queued seed blob moves up when it comes on screen; a seed waits for thumbnails being stored.

### What these scenarios found

**Known issue (S6): a blocked author's forwarded photo post still has its thumbnail fetched.** Bob
blocked Ada. Her post reaches him forwarded by another member (stored, hidden from him). The
thumbnail that came with that reply is dropped because its author is blocked
(`MediaFeature.storeThumbs`), but the post's `postStored` still wants the thumbnail: the `.thumb`
branch of `MediaFeature.want` has no block check, and `BlobRules.candidates` only leaves the
blocked author out as a server. So Bob asks Cal for it and stores it. He never sees it. Cost: one
thumbnail of traffic per such post. This is the thumbnail path, which was there before seeding and
is outside this lane's design, so it is recorded with `withKnownIssue` and not changed. The seed
part of S6 (no screen size fetched for a blocked author) holds.

**S10, measured 2026-12-11** (33 phones on one fabric, Ada's screen read held until 4 asks wait):
all 32 seeds hold the screen size; 60 blob requests reached Ada (bound asserted: 32 + 28 × 3 =
116); 32 transfers from Ada (asserted: at most 32, nobody is sent it twice by her); Ada never
answered more than 4 at once. Gap 16 (seeds that end `failed`) did not occur here.

**Row 19's change** is the design, not a defect: at 5 participants the two seeds now show the
screen size where they showed the thumbnail.

### Three-step verification (seeds)

All new and changed tests: 97 tests in the four suites (`PhotoScenarios`, `SyncFeatureSeedTests`,
`MediaFeatureTests`, `AppFeatureTests`).

(a) All passed, with 2 known issues (row 28's, and S6's above).

(b) One batch of mutations, all applied together:

| Mutation | Where |
|---|---|
| seed when the sender is *not* the author (`forwardable != (sender == author)`) | `SyncFeature.store` |
| thumbnails never attached to a pull reply (`request.thumbs == false`) | `SyncFeature` reply |
| `photoPostSeeded` routed twice, and retracts not told to media | `AppFeature` |
| `seedFetch` ignored; seeds do not wait for thumbnails being stored | `MediaFeature.postSeeded` |
| no blocked-author check, source nil, seed wants droppable when off screen | `MediaFeature.want` |
| `enqueue` always appends (no priority over seeds) | `MediaFeature.enqueue` |
| a seeded post read from the store is not checked for a retract | `MediaFeature.resolve` |

Every one of the 21 new or changed tests failed, every argument case included. The first batch
left S5 passing (it asserted only "nothing asked", which a broken seed also satisfies); S5 then
gained a live post as a control that the seeds must fetch, and failed under the batch.

(c) Reverted (the production diff is only the seed change). Full package suite after the revert:
853 tests, all passed, 6 known issues: row 28, S6, the two existing ones in `PublicGroupScenarios`
and `BlockScenarios`, and two in `SpreadSimulationTests` (another lane's, in progress at the time).

## Gaps that remain

Not covered by any test here, in rough order of how much a person could be affected.

1. **Everything `lockPhone()` stands in for.** That `MeshHost` keeps the mesh running, that iOS
   grants the 30 seconds, that the hub's push wakes a sleeping reader inside them. Only a device
   run shows these.
2. **Locking the phone in the instant after tapping Post.** The hold is asked for when the post is
   stored, a few milliseconds after the tap. `MeshHost.setActive(false)` before that stops the mesh,
   and `holdAfterPhotoPost` did not start it again. It now does, as a push wake does. The scenarios
   lock one second after posting, so this change has no test and has not been tried on a device.
3. **`MeshHost` waits `MediaLimits.standard.postHold`, not the injected limits.** The same today;
   they part if the dependency is ever overridden in the app.
4. **A transfer on the wire:** its time, its failing part-way, and the live limit on sends at once
   (`MeshRuntime(maxBlobSends:)`). Row 21 counts answers being worked out, which is the limit
   `MediaFeature` enforces; a slot is free again as soon as the bytes are read, before they are
   sent.
5. **A thumbnail arriving with a pull for a post already retracted on this phone** is stored until
   eviction (`MediaFeature.storeThumbs` does not look for a retract). Nobody sees it: the post is
   not shown and the photo is not served. An honest sender leaves it out (row 14); this needs a
   sender with its own software.
6. **`storeThumbs` does not check the ten-photo limit,** so the thumbnails of a hand-signed post of
   eleven are stored though never shown (row 23 checks they are not shown and nothing more is
   fetched).
7. **The retract check when fetching covers thumbnails only** (`postStored`). A post retracted in
   the store but not yet reported to media could have its screen size asked for; the holder
   refuses. No scenario found an order of events that shows it.
8. **`FeedFeature`'s refold reads the standard ten-photo limit, not the injected one.** No effect
   while they are equal.
9. **A cache budget smaller than one full-size photo** would evict what was just fetched and fetch
   it again on the next look. The standard budget is 500 MB.
10. **`membersOf` and `membersPage` requests do not ask for thumbnails.** Their replies carry no
    posts, so there is nothing to attach.
11. **Readers at exactly 29 s and 31 s,** an unidentified requester, real image encoding, the
    views: see "Cells with no scenario" and "What the harness does not model".
12. **More than a dozen phones.** The simulation stands in for them, with its own list of what it
    leaves out. (S10 runs 33, for the seed guard only.)

Seeds (S1 to S10):

13. **A seed whose app is not running when the post arrives fetches nothing** until the app runs
    and the post is on screen, as before (the spec's "Not covered"). The harness cannot show this
    at all: a phone on the air always runs its app, and a phone off the air is asleep.
14. **Seed fetches already in flight are not paused.** A visible post's fetch goes ahead of queued
    seed wants (S8), but if all 4 slots hold seed fetches it waits for one to finish. With real
    transfer time (300,000 bytes per photo) that wait is not modelled; the fabric moves bytes at once.
15. **A seeded blob counts as just shown.** `MediaFeature.fetch` marks every blob it stores as shown
    (`BlobStore.touch`), seeds included, so for eviction a seed's screen size is as fresh as one a
    person looked at. Eviction was left unchanged by design.
16. **A seed that is told "busy" by the author, and by every other candidate, through all three
    waits, ends `failed`** and is retried only by the existing rules (a candidate becomes reachable,
    the transport comes online, a tap). In S10 none did (32 of 32 hold it), but that is the
    fabric's instant transfers; with real transfer time the three waits (22 s in all) could run out.
17. **Which pull stores the post decides whether a phone seeds.** A phone nudged by the author and
    by a forwarder at nearly the same moment pulls from each (nudges coalesce per sender); if the
    forwarder's reply is stored first, the phone does not seed. The harness's ordering is its own;
    live ordering is not modelled.
18. **The cost on a metered connection:** up to 3,000,000 bytes per post on each seed, with no check
    of the network kind. Not modelled.
19. **A blocked author's forwarded photo post has its thumbnail fetched** (S6, known issue above).
20. **What the seed harness does not model:** real transfer time and partial transfers (the fabric
    moves bytes at once, so the slot contention in S7, S8 and S10 is made with a held disk read, not
    a slow link); battery and background limits on a seed; a seed's app being killed mid-fetch;
    membership spreading at real scale (S10 waits for it to settle before posting); more than 33
    phones.

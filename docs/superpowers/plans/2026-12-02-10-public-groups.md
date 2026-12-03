# Public Groups Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Groups anyone can join, with no coded size limit, where no phone sends more than 32 packets for its own record or 3 for someone else's.

**Architecture:** A new circle kind `open` whose membership is self-signed `join` records under an owner-signed charter (the existing `roster`, listing moderators). Above 64 participants a record goes to a bounded set of seeds, is forwarded a little by first-time receivers, and is reconciled by day digests. Private circles are untouched.

**Tech Stack:** Swift 6, TCA 1.26, sqlite-data/GRDB, Swift Testing, the `Packages/SocialKernel` package.

**Spec:** `docs/superpowers/specs/2026-12-02-large-groups-design.md`, section "Decisions (2026-12-02)". Read it before any task.

## Global Constraints

- Private groups, personal circles and Friends keep today's behaviour and the 64 cap. Every existing test passes unchanged, except where a signature in this plan forces a mechanical edit.
- Numbers, exactly: large above **64** participants; seeds **32**; membership seeds **8**; forward **3** below 300 known members, **2** from 300 to 1,000, **1** above; charter and ban forward **3**; forward only records issued in the last **24 hours**; at most **20** forwards per author per hour per group; digest catch-up for scopes holding more than **256** ids in the window; member pages of **500**; reconcile every **5 minutes** with up to **3** reachable participants; moderators at most **64**.
- No size limit on a public group anywhere in code.
- All numbers live in `SpreadLimits`, read through the `\.spreadLimits` dependency, so scenarios can shrink them.
- Schema migrations are append-only. New optional fields on `SyncRequest` and `SyncReply` must decode when absent.
- Tests never touch the real keychain or network. Sibling apps and pods are read-only.
- One shell command per invocation; no pipes, `&&`, `;`, `$(...)` or inline scripts. Scratch files in `/tmp/ReticaSocial/`.
- Build output per lane goes in `/tmp/ReticaSocial/dd-<lane>` (`swift test --package-path Packages/SocialKernel --scratch-path /tmp/ReticaSocial/dd-<lane> --filter <Suite>`). Delete it when the lane is done and report the space freed.
- Every new or changed test goes through the three steps: pass, mutate production code in one batch so all fail, revert and pass.
- Scenario tests follow `/Users/ell/development/ios/pods/ReTiCA/docs/testing-philosophy.md`: matrix first, whole phones over `AppWorld`, a defect found is recorded with `withKnownIssue`, never avoided.
- Tappable SwiftUI rows get `.frame(maxWidth: .infinity, alignment: .leading)` and `.contentShape(Rectangle())`.
- Commit with `git commit -F <file>`; trailer `Co-Authored-By: Claude Fable 5.2 <noreply@anthropic.com>`. Leave `xcschememanagement.plist` unstaged.

## Review Focus

1. **Joining while the person I learned of the group from is unreachable.** Expected: the group shows as "Joining…", completes when they become reachable, and survives a relaunch. Test in Task 5.
2. **A ban that arrives before the charter revision naming its author a moderator.** Expected: it takes effect once that charter arrives. Test in Task 2.
3. **A banned person signs a fresh `join`.** Expected: still out, on every phone holding the ban. Test in Task 2.
4. **The same record arriving from three forwarders at once.** Expected: stored once, forwarded once. Test in Task 3.
5. **A group card or invitation whose id does not match its owner and nonce.** Expected: never shown, never joinable. Tests in Tasks 2 and 5.

## Order and lanes

Task 1, then Task 2, each alone. Then three lanes side by side, split by file ownership:

| Lane | Tasks | Owns |
|---|---|---|
| sync | 3, 4 | `SyncFeature.swift`, `MeshClient.swift`, `RecordStore.swift`, `Schema.swift`, `MeshLinkRequests.swift`, `InMemoryFabric.swift`, new `Interest.swift`, `MemberPagingStore.swift` |
| screens | 5, 6 | `GroupsFeature.swift`, `GroupAcceptances.swift`, `GroupDetailFeature.swift`, `ProfileFeature.swift`, `ComposerFeature.swift`, `FeedFeature.swift`, `AppFeature.swift`, everything in `SocialUI`, new `GroupLink.swift` |
| notify | 7 | everything in `SocialNotify`, `NotifySnapshotBuilder.swift` |

Task 8 runs last, alone. A lane that needs a change in another lane's file asks the coordinator instead of editing it.

---

### Task 1: Spread functions and the simulation

**Files:**
- Create: `Sources/SocialKernel/Spread.swift`
- Test: `Tests/SocialKernelTests/SpreadTests.swift`, `Tests/SocialKernelTests/SpreadSimulationTests.swift`
- Create: `docs/testing/spread-limits.md`

**Interfaces — Produces:**

```swift
public struct SpreadLimits: Equatable, Sendable {
    public var largeAbove = 64
    public var maxSeeds = 32
    public var membershipSeeds = 8
    public var governanceForward = 3
    public var forwardMaxAgeMilliseconds: UInt64 = 24 * 60 * 60 * 1000
    public var forwardsPerAuthorPerHour = 20
    public var digestAbove = 256
    public var memberPage = 500
    public var reconcileInterval: Duration = .seconds(300)
    public var reconcilePeers = 3
    public func forward(knownMembers: Int) -> Int      // 3, 2, 1 at the constraint's thresholds
    public static let standard = SpreadLimits()
}
// DependencyKey: liveValue and testValue are .standard; DependencyValues.spreadLimits

public enum Spread {
    public enum Class: Equatable, Sendable { case content, governance, membership }
    public static func classify(_ kind: RecordKind) -> Class
    // roster, ban → governance; join, leave → membership; everything else → content
    public static func isLarge(_ participants: Int, limits: SpreadLimits) -> Bool   // participants > largeAbove
    public static func seeds(record: RecordID, kind: RecordKind, participants: Set<IdentityHash>,
                             interested: [IdentityHash], me: IdentityHash,
                             limits: SpreadLimits) -> [IdentityHash]
    public static func forwardTargets(record: RecordID, kind: RecordKind, participants: Set<IdentityHash>,
                                      me: IdentityHash, excluding: Set<IdentityHash>,
                                      limits: SpreadLimits) -> [IdentityHash]
}
```

`seeds`: never `me`. Not large: every participant, sorted. Large: `interested` that are participants, in the given order, cut to the cap (`maxSeeds`, or `membershipSeeds` for the membership class); then fill to the cap with the remaining participants in ascending `SHA256(record ‖ member)`.
`forwardTargets`: not large, or membership class: empty. Otherwise the first `n` participants not in `excluding` and not `me`, in ascending `SHA256(record ‖ me ‖ member)`, with `n = governanceForward` for governance and `forward(knownMembers: participants.count)` for content. The `me` in the hash makes different forwarders pick different people.

- [ ] **Step 1: Write `SpreadTests`.** One test per line:
  - `forwardCountsAtEveryThreshold`: `forward(knownMembers:)` is 3 at 65 and 299, 2 at 300 and 1,000, 1 at 1,001 and 100,000.
  - `atSixtyFourEveryoneIsASeed` and `atSixtyFiveSeedsAreCapped`: 63 seeds, then 32.
  - `interestedComeFirstAndAreCapped`: 40 interested of 500 gives exactly the first 32 of them.
  - `interestedOutsideTheGroupAreIgnored`.
  - `seedsNeverIncludeMe`, `seedsAreTheSameOnEveryCall`, `seedsDifferBetweenRecords`.
  - `membershipRecordsGetEightSeedsAndNoForward`.
  - `governanceForwardsThreeEvenAboveAThousand`.
  - `twoForwardersPickDifferentTargets` (500 members; the two target sets are not equal).
  - `forwardSkipsExcludedAndMe`.
  - `smallCirclesNeverForward`.
- [ ] **Step 2: Run; expect compile failure.** `--filter SpreadTests`
- [ ] **Step 3: Implement `Spread.swift`.**
- [ ] **Step 4: Run; expect pass.**
- [ ] **Step 5: Write `SpreadSimulationTests`.** A discrete-event model in the test target that calls the real `Spread.seeds` and `Spread.forwardTargets`. Model: each member has `opens` sessions a day of `minutes` each at seeded-random times; a packet to a sleeping member waits in its inbox and is read at its next open (the push hub); an awake member that reads a record for the first time forwards; an awake member reconciles with up to 3 other awake members every 5 minutes. Port the schedule logic from `docs/superpowers/specs/2026-12-02-large-groups-model.py`. Fixed seed, so results are stable. Guards, each a test:
  - `busyThousandReachesEveryoneAtFirstLook`: 1,000 members, 6 opens of 3 minutes: at least 99% hold the record at the end of their first session after posting.
  - `quietHundredIsRescuedByForwarding`: 100 members, 2 opens of 2 minutes: at least 65% at first look and 80% at second; and with forwarding turned off the first-look figure is at least 15 points lower.
  - `noPhoneExceedsItsBudget`: at 100, 300, 1,000 and 3,000 members, the author sends at most 32 packets and every other phone at most `forward(knownMembers:)` for one record.
  - `totalTrafficPerMemberIsBounded`: total packets for one record are at most 4 per member at each of those sizes.
  If a guard's figure cannot be met with the constraint's numbers, stop and report the measured figures; do not loosen the guard or the numbers silently.
- [ ] **Step 6: Run; expect pass.** Then the three-step verification: mutate `seeds` to return an empty list above 64 and `forward(knownMembers:)` to return 10; every simulation and threshold test must fail.
- [ ] **Step 7: The limits report.** Add a disabled-by-default test `publishLimitsTable` (`.enabled(if: ProcessInfo.processInfo.environment["SPREAD_REPORT"] != nil)`) that prints, for 100; 1,000; 10,000 and 100,000 members, busy and quiet: first-look and second-look coverage, total packets, author packets, and bytes to hold every `join` (measure one signed `join` and multiply). Run it once, and write the table and what it shows into `docs/testing/spread-limits.md`, including which size first misses 90% at second look or exceeds 50 MB of joins, and what the model leaves out (copy the list from the spec).
- [ ] **Step 8: Commit.**

---

### Task 2: Kernel records, membership and authorization

**Files:**
- Modify: `Sources/SocialKernel/RecordKind.swift`, `Bodies.swift`, `Circles.swift`, `Authorization.swift`
- Create: `Sources/SocialKernel/OpenMembership.swift`
- Test: `Tests/SocialKernelTests/OpenMembershipTests.swift`; extend `CirclesTests.swift`, `AuthorizationTests.swift`

**Interfaces — Produces:**

```swift
// RecordKind adds: join, ban, groupCard, invite        // CircleKind adds: open
public struct JoinBody: Codable, Equatable, Sendable { public var circle: CircleID }
public struct BanBody: Codable, Equatable, Sendable {
    public var circle: CircleID; public var member: IdentityHash; public var lifted: Bool
}
/// The body of both `groupCard` (my public log) and `invite` (a direct scope).
public struct GroupPointer: Codable, Equatable, Hashable, Sendable {
    public var circle: CircleID; public var owner: IdentityHash
    public var nonce: CircleNonce; public var name: String
    public var isValid: Bool      // circle == CircleID.derived(owner:nonce:), name non-empty after trimming
}

public struct OpenMembership: Equatable, Sendable {
    public var participants: Set<IdentityHash>     // joined and not banned
    public var banned: Set<IdentityHash>
    public mutating func apply(_ record: RecordEnvelope, moderators: Set<IdentityHash>) -> Bool
}

// CircleBook gains (the stored property in the struct itself, not an extension):
extension CircleBook {
    public private(set) var open: [CircleID: OpenMembership]
    @discardableResult public mutating func applyMembership(_ record: RecordEnvelope) -> Bool
    public func participants(of id: CircleID) -> Set<IdentityHash>
    public func isBanned(_ person: IdentityHash, in id: CircleID) -> Bool
    public static func rebuild(from rosters: [SignedRecord<RosterBody>],
                               membership: [RecordEnvelope]) -> CircleBook
}
```

Rules:
- For an `open` circle, `Circle.members` is the moderators (owner included, at most 64); an empty roster dissolves it, as for every kind.
- `OpenMembership.apply`: a person's newest own `join` or `leave` by `(issuedAt, id)` decides whether they joined. A `ban` counts only if its author is in `moderators` and its target is not the circle's owner; the newest `ban` per target by `(issuedAt, id)` decides, `lifted` clearing it. Bans from non-moderators are remembered, not applied, so they take effect if a later charter names their author (keep them in a private list and re-evaluate when `moderators` changes).
- `participants(of:)`: `Circle.members` for `friends`, `group`, `personal`; for `open`, joined minus banned, plus the owner, empty once dissolved.
- `circles(containing:)` uses `participants(of:)`.
- `applyMembership` ignores records for circles that are unknown or not `open`.
- `Authorization.mayRead(.circle(id))` for a known, undissolved `open` circle: true for any reader, including `nil`.
- `Authorization.mayWrite` in an `open` circle: `roster` as today; `join`: body names this circle and the author is not banned; `leave`: the author is a participant; `ban`: the author is in `Circle.members` and the target is not the owner; any other kind: the author is a participant. `join` and `ban` in a circle of any other kind: refused. `groupCard` is accepted only in a `publicLog` scope and `invite` only in a `direct` scope, each only with a body that decodes as a valid `GroupPointer`.

- [ ] **Step 1: Write the tests.** `OpenMembershipTests`: `joinThenLeaveIsOut`, `leaveThenJoinIsIn`, `equalTimestampsBreakByRecordID`, `moderatorBanRemoves`, `liftedBanRestores`, `aFreshJoinAfterABanStaysOut`, `banByANonModeratorIsIgnored`, `banBeforeItsAuthorBecomesModeratorAppliesAfter`, `banAfterItsAuthorIsDemotedStopsCounting`, `theOwnerCannotBeBanned`, `theOwnerIsAParticipantWithoutJoining`, `rebuildGivesTheSameBookInAnyOrder` (shuffle the inputs three ways). `CirclesTests`: `joinInAPrivateGroupChangesNothing`, `openRosterAboveSixtyFourModeratorsIsRefused`, `dissolvedOpenCircleHasNoParticipants`. `AuthorizationTests`: one test per rule line above, each with the refusing case beside the accepting one, plus `anyoneReadsAnOpenCircle`, `aStrangerStillCannotReadAPrivateGroup`, `aPointerWhoseIdDoesNotMatchIsRefused`.
- [ ] **Step 2: Run; expect compile failure.**
- [ ] **Step 3: Implement.** Fix the mechanical fallout of the new enum cases across the package (exhaustive switches): in `SocialNotify`, `NotifyJudge`, feature reducers and views, treat `open` as `group` and the new kinds as silent or ignored for now, each with a `// Task N` comment naming the task that replaces it.
- [ ] **Step 4: Run the whole package suite; expect pass.**
- [ ] **Step 5: Three-step verification** (mutations: ignore `moderators` in `apply`; drop the banned check from `participants`; return true for every `mayWrite` in an open circle).
- [ ] **Step 6: Commit.**

---

### Task 3 (sync lane): Send, forward and accept in open circles

**Files:**
- Modify: `Sources/SocialFeatures/SyncFeature.swift`, `Sources/SocialKernel/MeshClient.swift`
- Create: `Sources/SocialFeatures/Interest.swift`
- Test: `Tests/SocialFeaturesTests/SpreadSyncTests.swift`; extend `SyncFeatureTests.swift`

**Interfaces — Consumes:** Task 1 and Task 2. **Produces:**

```swift
public enum Interest {
    /// post → my friends; comment → the post's author and its earlier commenters;
    /// reaction, retract → the target's author; anything else → none.
    public static func of(_ record: RecordEnvelope, friends: Set<IdentityHash>,
                          store: RecordStore) async -> [IdentityHash]
}
extension Recipients {
    public static func of(_ record: RecordEnvelope, me: IdentityHash, book: CircleBook,
                          friends: Set<IdentityHash>, interested: [IdentityHash],
                          limits: SpreadLimits) -> [IdentityHash]
}
// SyncRequest adds:  public var membersOf: [IdentityHash]?   (decode when absent)
// SyncFeature.Action.Delegate adds:  case membershipChanged(CircleID)
```

Behaviour:
- **Send.** In a circle, recipients are `book.participants(of:)`; when that is large, `Spread.seeds`. Only seeds get outbox rows.
- **Book.** `start` rebuilds with `CircleBook.rebuild(from:membership:)`. `accept` applies `join`, `leave` and `ban` with `applyMembership`; when an `open` roster applies, rebuild that circle's membership from the store (a moderator change can revive or void bans); send `.delegate(.membershipChanged)`.
- **Held for a join.** A record in an open circle whose author is not yet a participant, and not banned, is held (the existing `held` list and limits) and a pull with `membersOf: [author]` goes to the peer it came from. The responder answers `membersOf` with each named person's newest `join`, `leave` and `ban` in that scope, whatever their age.
- **Forward.** After the store reports a record as newly inserted: if its circle is large, it was issued within `forwardMaxAgeMilliseconds`, I am a participant and not its author, and the per-author hourly count is under the limit, deliver it to `Spread.forwardTargets(…, excluding: [author, the peer it came from])`. No outbox rows. The per-author count lives in `State` (`forwardLog`), trimmed to the last hour.
- **Serve.** A reply in an open circle never includes records by a banned author, other than their `leave`.
- **Nudges.** `nudgeIsPlausible` for a known open circle: true when I am a participant or have a join in progress (`State.joining: Set<CircleID>`, set by `Action.joinStarted(CircleID)`, cleared when I become a participant).
- **Reachability.** `peerReachable` does not trigger a pull of a large circle (Task 4's timer covers them); small circles as today.

- [ ] **Step 1: Write `SpreadSyncTests`** with `TestStore` and `InMemoryFabric`, `spreadLimits` shrunk to `largeAbove: 4, maxSeeds: 2, membershipSeeds: 2`, forward 1: `aPostInALargeCircleGoesOnlyToSeeds` (and writes outbox rows only for them); `atTheThresholdEveryoneIsStillSent` (4 participants) beside `oneAboveItIsSeeded` (5); `myFriendsInTheGroupAreSeededFirst`; `aCommentSeedsThePostAuthorAndEarlierCommenters`; `aFirstReceiptIsForwardedOnce`; `theSameRecordFromThreeForwardersIsForwardedOnce`; `aDayOldRecordIsNotForwarded`; `theTwentyFirstRecordFromOneAuthorInAnHourIsStoredNotForwarded` (limit set to 2 in the test, third record); `forwardsNeverGoBackToTheAuthorOrSender`; `forwardsWriteNoOutboxRows`; `aJoinIsNeverForwarded`; `aBanIsForwardedToThree`; `aPostFromAnUnknownAuthorIsHeldThenFiledWhenTheirJoinArrives`; `aPostFromABannedAuthorIsDropped`; `membersOfReturnsOnlyThatPersonsMembershipRecords`; `aBannedAuthorsPostsAreNotServed`; `aModeratorChangeRevivesAnEarlierBan`.
- [ ] **Step 2: Run; expect failure.**
- [ ] **Step 3: Implement.** Update the one existing caller of `Recipients.of` and its tests to the new signature.
- [ ] **Step 4: Run the whole suite; expect pass.**
- [ ] **Step 5: Three-step verification** (mutations: seeds replaced by all participants; forward regardless of first receipt; skip the hold for unknown authors; serve banned authors).
- [ ] **Step 6: Commit.**

---

### Task 4 (sync lane): Digest catch-up, member pages and the reconcile timer

**Files:**
- Create: `Sources/SocialKernel/ScopeDigest.swift`, `Sources/SocialStore/MemberPagingStore.swift`
- Modify: `MeshClient.swift`, `RecordStore.swift`, `Schema.swift` (migration `2026-12-02 member paging`), `SyncFeature.swift`, `SocialMesh/MeshLinkRequests.swift`, `SocialMeshTestSupport/InMemoryFabric.swift`, `ReticaSocial/AppRuntime.swift` (one line installing the store)
- Test: `Tests/SocialKernelTests/ScopeDigestTests.swift`, `Tests/SocialStoreTests/MemberPagingStoreTests.swift`, `Tests/SocialFeaturesTests/CatchUpTests.swift`

**Interfaces — Produces:**

```swift
public struct DayDigest: Codable, Equatable, Sendable { public var day: UInt32; public var xor: Data }  // 8 bytes
public enum ScopeDigest {
    public static func day(of issuedAt: UInt64) -> UInt32                     // UTC days since 1970
    public static func days(_ stamps: [RecordStamp]) -> [DayDigest]           // sorted by day; XOR of the first 8 id bytes
    public static func governance(_ ids: [RecordID]) -> Data                  // 8 bytes, order-independent
}
public struct RecordStamp: Equatable, Sendable { public var id: RecordID; public var issuedAt: UInt64; public var kind: RecordKind }
// RecordStore adds:  var stamps: @Sendable (_ scope: Scope, _ since: UInt64) async throws -> [RecordStamp]
// SyncRequest adds (all optional): digest: [DayDigest]?, governance: Data?, want: [RecordID]?,
//                                  membersAfter: IdentityHash?, membersPage: Bool?
// SyncReply adds (all optional):   differing: [DayIDs]?  (day + its ids), nextMember: IdentityHash?
public struct MemberPagingStore: Sendable {      // table member_paging(circle PRIMARY KEY, cursor BLOB NULL, done INTEGER)
    public var cursor: @Sendable (CircleID) async throws -> (after: IdentityHash?, done: Bool)?
    public var save: @Sendable (CircleID, _ after: IdentityHash?, _ done: Bool) async throws -> Void
    // .live(db:), .inMemory(), testValue = in-memory
}
```

Behaviour:
- **Which form.** A pull uses `have` (today's form) unless the scope holds more than `digestAbove` ids in the 30-day window; then `have` is empty and `digest` and `governance` are set. `governance` covers every `roster` and `ban` I hold in the scope, of any age.
- **Responder, digest form.** `differing` lists, for each day where its own digest differs from the request's or the request has none, that day's ids. If `governance` differs, the reply's `records` hold every `roster` and `ban` in the scope. The reply is capped as today.
- **Requester.** For each id in `differing` it lacks, a second request with `want` fetches them, at most 500 ids per request. A `want` request is answered with exactly those records the requester may read.
- **Member pages.** `membersPage: true` with `membersAfter` returns up to `memberPage` `join` records of current participants in ascending author order after the cursor, and `nextMember` when more remain. A phone pages a circle from the peer it joined through, saves the cursor after each page, and resumes at launch for any circle whose row is not `done`.
- **Timer.** While running, every `reconcileInterval` (the injected clock), for each large circle I am in: pull from up to `reconcilePeers` participants for whom `mesh.hasPath` is true, ordered by `SHA256(me ‖ interval number ‖ member)`. Launch and `transportOnline` do the same once.
- **Live transport.** `MeshLinkRequests` already carries `SyncRequest` and `SyncReply` as JSON; confirm the new fields round-trip and that a peer running the old struct decodes a new request (test with a copy of the old struct in the test file).

- [ ] **Step 1: Write the tests.** `ScopeDigestTests`: `sameIdsInAnyOrderGiveTheSameDigest`, `oneMissingIdChangesOnlyItsDay`, `midnightUTCSplitsDays` (23:59:59.999 and 00:00:00.000), `emptyScopeGivesNoDays`. `MemberPagingStoreTests`: `savesAndResumes`, `doneIsRemembered`. `CatchUpTests`: `atTwoHundredFiftySixIdsThePullStillListsThem` beside `atTwoHundredFiftySevenItSendsDigests`; `onlyTheDifferingDaysAreListed`; `theMissingRecordsArriveInASecondRequest`; `identicalScopesExchangeNoRecords` (guard: the reply is under 200 bytes); `aBanOlderThanThirtyDaysStillArrives`; `aStrangerAskingWantForAPrivateGroupGetsNothing`; `membersArriveInPagesOfFiveHundredAndResumeAfterRelaunch` (page size 3 in the test); `theTimerPullsOnlyLargeCirclesFromAtMostThreeReachablePeers`; `anOldPeerDecodesANewRequest`.
- [ ] **Step 2: Run; expect failure.**
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run the whole suite; expect pass.**
- [ ] **Step 5: Three-step verification** (mutations: XOR ignores the last id; governance digest left out of the comparison; `want` served without the read check; the page cursor not saved).
- [ ] **Step 6: Commit.**

---

### Task 5 (screens lane): Create, join, leave, and groups on a profile

**Files:**
- Modify: `GroupsFeature.swift`, `GroupDetailFeature.swift`, `ProfileFeature.swift`, `ComposerFeature.swift`, `FeedFeature.swift`, `AppFeature.swift`; `SocialUI/NewGroupView.swift`, `GroupsView.swift`, `GroupDetailView.swift`, `GroupMembersView.swift`, `ProfileView.swift`
- Test: extend `GroupsFeatureTests.swift`, `ProfileFeatureTests.swift`, `ComposerFeatureTests.swift`, `FeedFeatureTests.swift`

**Interfaces — Consumes:** Task 2; `SyncFeature.Action.joinStarted`, `.pullScope`, `.publish`, `Delegate.membershipChanged` from Task 3 (until that lands, write against the names here). **Produces:**

```swift
// GroupsFeature.State adds:
//   var joining: [CircleID: Joining]      struct Joining: Equatable { var pointer: GroupPointer; var via: IdentityHash }
// GroupsFeature.Action adds:
//   case createTapped(name: String, members: Set<IdentityHash>, isPublic: Bool)   // replaces the two-argument form
//   case joinTapped(GroupPointer, via: IdentityHash)
// ProfileFeature.State adds:  var groupCards: [GroupPointer]
// ProfileFeature.Action adds: case joinGroupTapped(GroupPointer); Delegate.joinGroup(GroupPointer, via: IdentityHash)
```

Behaviour:
- **Create.** New Group has a "Public group" switch, off by default, with the line "Anyone can join, read and post. This cannot be changed later." A public group's first roster has kind `open` and lists only me; the friend picker is hidden when the switch is on. Creating one also publishes my `groupCard`.
- **Join.** `joinTapped` ignores an invalid pointer, a group I am in, and one I am banned from. Otherwise it records `joining[circle]`, persists it (reuse `GroupAcceptances`' storage with a new "joining" mark holding the pointer and `via`), sends `joinStarted` and a pull of the circle from `via`. When the book gains the circle, it publishes my `join` and my `groupCard` and clears the entry. While waiting the Groups tab shows the group's name with "Joining…". A relaunch reloads the entry and pulls again; so does `via` becoming reachable.
- **Leave.** For an open circle: publish `leave`, and a `retract` of my `groupCard` for it. The owner of a public group has Delete (an empty roster) instead of Leave.
- **Profile.** `groupCards` is folded from the person's public log: valid `groupCard` records not retracted by their author, newest per circle, sorted by name. The section "Groups" appears when it is not empty; each row shows the name and a Join button, "Joined" when I am in it, "Joining…" when in progress. `via` is the profile's person.
- **Group page.** Header shows "Public group" and "N members" (`participants(of:)` count, with "known" appended while member paging is not done). The member list shows Moderators, then Members.
- **Composer.** Open circles I am in appear as audiences, labelled "<Name> (public)".
- **Feed.** Records in an open circle by an author banned there are hidden (`book.isBanned`), as blocked authors are.

- [ ] **Step 1: Write the tests.** `GroupsFeatureTests`: `creatingAPublicGroupPublishesAnOpenRosterAndMyCard`, `creatingAPrivateGroupPublishesNoCard`, `joinPullsTheCharterFirstAndPublishesTheJoinOnlyWhenItArrives`, `joinWithAMismatchedPointerDoesNothing`, `joinSurvivesARelaunch`, `joinRetriesWhenViaBecomesReachable`, `joiningAGroupIAmBannedFromDoesNothing`, `leavingAPublicGroupRetractsMyCard`, `theOwnerOfAPublicGroupCannotLeave`. `ProfileFeatureTests`: `cardsAppearSortedByName`, `aRetractedCardIsGone`, `aCardWithAMismatchedIdIsNotShown`, `aCardRetractedBySomeoneElseStays`, `joinFromAProfileNamesThatPersonAsVia`. `ComposerFeatureTests`: `publicGroupsAreOfferedWithTheirLabel`. `FeedFeatureTests`: `aBannedAuthorsPostsInThatGroupAreHidden`, `theirPostsElsewhereStillShow`.
- [ ] **Step 2: Run; expect failure.** — [ ] **Step 3: Implement.** — [ ] **Step 4: Whole suite passes.**
- [ ] **Step 5: Three-step verification** (mutations: publish the join before the charter arrives; skip the pointer check; do not retract the card on leave; show banned authors).
- [ ] **Step 6: Commit.**

---

### Task 6 (screens lane): Invitations, codes, moderators and bans

**Files:**
- Create: `Sources/SocialKernel/GroupLink.swift`
- Modify: `GroupsFeature.swift`, `GroupDetailFeature.swift` (and its members feature), `FriendsFeature.swift` only for scanner routing if the scanner lives there; `SocialUI/GroupsView.swift`, `GroupMembersView.swift`, `GroupDetailView.swift`, `QRScannerView.swift`
- Test: `Tests/SocialKernelTests/GroupLinkTests.swift`; extend `GroupsFeatureTests.swift`, `GroupDetailFeatureTests.swift`

**Interfaces — Produces:**

```swift
public struct GroupLink: Equatable, Sendable {
    public var pointer: GroupPointer; public var via: ContactID
    public var uri: String                                   // same scheme and query style as ContactID.uri, host "group"
    public static func parse(_ payload: String) -> GroupLink?   // nil unless pointer.isValid
}
// GroupsFeature.State adds:  var invitations: IdentifiedArrayOf<Invitation>
//   struct Invitation: Equatable, Identifiable { var pointer: GroupPointer; var from: IdentityHash; var id: CircleID }
// GroupsFeature.Action adds: case declineInvitationTapped(CircleID); case linkScanned(GroupLink)
// Members feature adds: inviteTapped(Set<IdentityHash>), banTapped(IdentityHash), restoreTapped(IdentityHash),
//                       setModerator(IdentityHash, Bool)
```

Behaviour:
- **Invite.** Any participant of a public group sees "Invite friends": a picker of my friends who are not participants and not blocked. Each choice publishes an `invite` record in `direct(me, them)`.
- **Receiving.** `invitations` is folded from `invite` records addressed to me: valid pointer, sender not blocked, group not already mine, not declined; newest per circle. The Groups tab's pending section shows "<Sender> invited you to <Name>" with Join (`joinTapped(pointer, via: sender)`) and Decline (a local mark in `GroupAcceptances`; nothing is sent).
- **Code.** A public group's page has "Share code": a QR of `GroupLink.uri` with `via` me. The scanner recognises a group link and sends `linkScanned`, which adds an invitation from `via`. A contact code still goes where it goes today.
- **Moderators.** The owner sees "Make moderator" and "Remove as moderator" on a member: a new roster revision with the changed list. At 64 the action is disabled with "A group can have up to 64 moderators."
- **Bans.** The owner and moderators see "Remove from group" on a member who is not the owner: publishes `ban`. A "Removed people" list shows banned people with "Restore", publishing `ban` with `lifted: true`. A moderator cannot remove the owner; the owner can remove a moderator (which also needs the roster revision dropping them, done in the same action).
- **Being banned.** The group leaves my Groups tab and my feed; my `groupCard` for it is retracted.

- [ ] **Step 1: Write the tests.** `GroupLinkTests`: `roundTrips`, `aMismatchedIdDoesNotParse`, `aContactCodeIsNotAGroupLink`, `aNameWithSpacesAndEmojiRoundTrips`. `GroupsFeatureTests`: `anInvitationShowsWithItsSendersName`, `anInvitationFromABlockedPersonIsHidden`, `anInvitationToAGroupIAmInIsHidden`, `declineHidesItAndSendsNothing`, `joinFromAnInvitationUsesTheSenderAsVia`, `aScannedGroupCodeBecomesAnInvitation`, `beingBannedRemovesTheGroupAndRetractsMyCard`. `GroupDetailFeatureTests`: `anyMemberCanInvite`, `invitingPublishesOneDirectRecordPerFriend`, `onlyTheOwnerChangesModerators`, `theSixtyFifthModeratorIsRefused` beside `theSixtyFourthIsAccepted`, `aModeratorBans`, `aPlainMemberSeesNoRemoveAction`, `aModeratorCannotRemoveTheOwner`, `removingAModeratorAlsoDropsThemFromTheCharter`, `restoreLiftsTheBan`.
- [ ] **Step 2: Run; expect failure.** — [ ] **Step 3: Implement.** — [ ] **Step 4: Whole suite passes.**
- [ ] **Step 5: Three-step verification** (mutations: show invitations from blocked senders; let any member publish a ban; allow a 65th moderator; parse links without the id check).
- [ ] **Step 6: Commit.**

---

### Task 7 (notify lane): Banners in public groups

**Files:**
- Modify: `SocialNotify/NotifySnapshot.swift`, `NotifyJudge.swift`, `SocialFeatures/NotifySnapshotBuilder.swift`
- Test: extend `Tests/SocialNotifyTests/NotifyJudgeTests.swift`, `NotifySnapshotTests.swift`, `Tests/SocialFeaturesTests/NotifySnapshotTests.swift`

**Interfaces — Produces:**

```swift
// NotifySnapshot.currentVersion = 2
// NotifySnapshot.CircleKind adds: open
// NotifySnapshot.CircleInfo adds: var large: Bool      // members is empty when large
// NotifySnapshot adds: var threads: [Data]             // ids of posts I commented on, newest 500
```

Rules, for a packet in an `open` circle I am in:
- Not large: as a private group today.
- Large, post: banner only when the author is my friend. Title "<Name> in <Group>".
- Large, comment: banner only when its post is in `myPosts` or `threads`.
- `invite` (direct scope): banner "<Sender> invited you to <Group>" unless the sender is blocked; the group name comes from the record's body.
- `join`, `leave`, `ban`, `groupCard`, and anything from a blocked sender: silent.
- A snapshot of version 1 is ignored, as an unreadable one is today (fallback banner).

- [ ] **Step 1: Write the tests.** `NotifyJudgeTests`: one test on each side of every rule above (`aFriendsPostInALargeGroupBanners` beside `aStrangersPostInALargeGroupIsSilent`; `aCommentOnMyPost…`, `…OnAThreadIJoined…`, `…OnSomeoneElsesPostIsSilent`; `aSmallPublicGroupNotifiesEveryone`; `anInviteBanners`, `anInviteFromABlockedPersonIsSilent`; `joinsLeavesBansAndCardsAreSilent`; `aVersionOneSnapshotFallsBack`). Builder tests: `aGroupOfSixtyFourListsItsMembers` beside `oneOfSixtyFiveIsMarkedLargeWithNoMembers`; `threadsHoldThePostsICommentedOn`; `threadsAreCappedAtFiveHundred`.
- [ ] **Step 2: Run; expect failure.** — [ ] **Step 3: Implement.** — [ ] **Step 4: Whole suite passes.**
- [ ] **Step 5: Three-step verification** (mutations: banner for every post in a large group; ignore `threads`; drop the blocked check on invites; mark no circle large).
- [ ] **Step 6: Commit.**

---

### Task 8: Whole-phone scenarios, the simulator build, and the gaps

**Files:**
- Create: `docs/testing/public-group-scenarios.md`, `Tests/SocialFeaturesTests/PublicGroupScenarios.swift`
- Modify: `Tests/SocialFeaturesTests/AppWorld.swift`

`AppWorld` gains: a `limits: SpreadLimits` parameter passed to every phone; `createPublicGroup(_:)`, `joinFromProfile(of:group:)`, `invite(_:to:)`, `joinInvitation(_:)`, `declineInvitation(_:)`, `scanGroupCode(of:group:)`, `ban(_:in:)`, `restore(_:in:)`, `makeModerator(_:in:)`, `profileGroups(of:)`, `sleep()` and `wake()` (offline with `offlinePackets = .heldForRecipient`, then online), and `advance(minutes:)` driving the reconcile timer.

- [ ] **Step 1: Write the matrix** in `public-group-scenarios.md` before any test: rows are behaviours a person can state in a sentence; columns are which side of each boundary (64 or 65 participants, with the limit shrunk to 4 or 5 in the world; awake or asleep; friend or stranger; member, moderator or owner; banned or not; before or after relaunch). Empty cells say "none" with a reason. State what the harness does not model: real hub timing, radio loss, more than a few dozen phones.
- [ ] **Step 2: Write `PublicGroupScenarios`**, limits `largeAbove: 4, maxSeeds: 2, membershipSeeds: 2`, forward 1 unless a row says otherwise. At least:
  - `aFriendJoinsFromMyProfileAndWeSeeEachOthersPosts`
  - `aStrangerJoinsThroughAMembersProfileAndTheOwnerSeesTheirPost`
  - `anInvitedFriendJoins`, `aDeclinedInvitationLeavesNoTraceForTheSender`
  - `aScannedCodeJoins`
  - `joinWhileTheInviterIsAsleepCompletesWhenTheyWake`, and the same across a relaunch
  - `leavingRemovesTheGroupFromMyProfileOnAFriendsPhone`
  - `aBannedMembersPostsVanishForEveryoneAndTheirNextPostIsRefused`, `restoreBringsThemBack`
  - `aBanFromAPlainMemberChangesNothingOnAnyPhone`
  - `aPrivateGroupCannotBeJoinedWithASelfSignedJoin`
  - `aDeletedPublicGroupRefusesNewJoins`
  - `atFourParticipantsEveryoneIsSentThePost` beside `atFiveOnlySeedsAre`
  - `twelvePhonesHalfAsleepAllHaveThePostAfterTheyWakeAndReconcile`
  - guard `inThatRunNoPhoneSentMoreThanItsBudget` (author at most 2, every other phone at most 1, per record, from the fabric's counters)
  - `aLongPostThatOnlyFitsANudgeReachesASleeperThroughAThirdPhone`
  - `aPostArrivingBeforeItsAuthorsJoinShowsOnceTheJoinIsFetched`
  - `aBlockedMembersPostsAreHiddenAndNothingIsSentToThem`
  - `aFriendsPostInALargeGroupBannersAndAStrangersDoesNot` (through the snapshot and `NotifyJudge`)
  - `privateGroupsBehaveExactlyAsBefore` (one existing group scenario rerun under the shrunk limits)
- [ ] **Step 3: Run; then the three-step verification** with one batch of mutations across Tasks 2 to 7's production code (seeds return everyone; `mayWrite` ignores bans; join published before the charter; forward disabled; card not retracted).
- [ ] **Step 4: Build the app for the iOS Simulator** (`xcodebuild … -derivedDataPath /tmp/ReticaSocial/dd-verify`), launch it, and exercise by hand what one phone can show: create a public group, see it on my own profile, the Share code screen, the member list, Delete. Report anything not run.
- [ ] **Step 5: Publish the gaps** at the end of `public-group-scenarios.md`: everything not verified on two real devices, the sizes the simulation says break first (from `spread-limits.md`), and the known issues recorded.
- [ ] **Step 6: Delete every `dd-*` folder this plan created; report the space freed. Commit.**

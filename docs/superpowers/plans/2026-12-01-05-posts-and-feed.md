# Posts and Feed Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A person writes a post to Public or Friends, sees a chronological feed of everything they may read, opens a post to comment and react, deletes their own, and sees a person's timeline on their profile.

**Architecture:** The feed is a pure fold over stored `post`, `comment`, `reaction` and `retract` records, recomputed from `SyncFeature`'s `.stored` delegate. The composer chooses a `Scope`; publishing is `SyncFeature.publish`.

**Spec:** `docs/superpowers/specs/2026-12-01-reticasocial-design.md` (sections "Records", "Feed").

**Depends on:** plans 1, 2 and 4.

## Global Constraints

Plans 1, 2 and 4's, plus:

- Post text: 1 to 5,000 characters after trimming. Comment text: 1 to 1,000. Text only in this plan.
- Feed order: descending `min(issuedAt, receivedAt)`; ties broken by record id. Nothing else reorders it.
- A comment or reaction is published in its post's scope, to that scope's recipients.
- Only the author's own `retract` removes a record. A retracted post shows nowhere; its comments go with it.
- One reaction per person per target; the latest wins; an empty emoji removes it. Offer 👍 ❤️ 😂 😮 😢.
- The composer's default audience is Friends. The audience badge on every post reads "Public", "Friends" or the circle's name.
- The composer shows a live note under the text box: "Short posts arrive instantly, even when friends' phones are asleep" while the post fits one packet, and "Longer posts arrive when friends next open the app" once it does not (use the real `SyncPacket` size check).

## Review Focus

- A post whose author's clock is a day ahead must not sit at the top of the feed.
- A comment arriving before its post must appear under the post once the post arrives.
- A `retract` signed by someone other than the target's author must change nothing.
- A post from a person I have since unfriended must leave my feed (I am no longer in their roster's scope of trust: hide posts whose scope I can no longer read).
- An empty feed must say what to do next ("Add a friend to see their posts"), not show a blank screen.

---

### Task 1: Bodies and the feed fold

**Files:** `SocialKernel/PostBodies.swift`, `SocialKernel/FeedFold.swift`; tests `Tests/SocialKernelTests/FeedFoldTests.swift`.

**Produces:**

```swift
public struct PostBody: Codable, Equatable, Sendable { public var text: String; public var blobs: [Data] }     // blobs empty in this plan
public struct CommentBody: Codable, Equatable, Sendable { public var post: RecordID; public var text: String }
public struct ReactionBody: Codable, Equatable, Sendable { public var target: RecordID; public var emoji: String }
public struct RetractBody: Codable, Equatable, Sendable { public var target: RecordID }

public struct FeedItem: Equatable, Sendable, Identifiable {
  public var id: RecordID; public var author: IdentityHash; public var scope: Scope
  public var text: String; public var sortTime: UInt64
  public var comments: [FeedComment]; public var reactions: [String: Int]; public var myReaction: String?
}
public struct FeedComment: Equatable, Sendable, Identifiable { public var id: RecordID; public var author: IdentityHash; public var text: String; public var time: UInt64 }
public enum FeedFold {
  public static func items(me: IdentityHash, records: [(RecordEnvelope, receivedAt: UInt64)], book: CircleBook) -> [FeedItem]
  public static func timeline(of person: IdentityHash, in items: [FeedItem]) -> [FeedItem]
}
```

If plan 2's scenario harness defined its own minimal `PostBody`, replace it with this one.

- [ ] Tests first: order by clamped time with a future-dated post; comment before post; reaction replace and remove; retract by author removes post and comments; retract by another person is ignored; a post in a circle I cannot read is excluded; `timeline(of:)` filters by author.
- [ ] Implement; pass; mutate (sort by raw `issuedAt`; accept any retract); fail; revert.

### Task 2: Feed, composer and post detail reducers

**Files:** `SocialFeatures/FeedFeature.swift`, `ComposerFeature.swift`, `PostDetailFeature.swift`; tests alongside; scenarios `Tests/SocialFeaturesTests/PostScenarios.swift`.

**Produces:** `FeedFeature.State { items: IdentifiedArrayOf<FeedItem>; composer: ComposerFeature.State; @Presents detail }`; `ComposerFeature.State { text; audience: Scope; choices: [AudienceChoice]; fitsOnePacket: Bool }` where choices are Public, Friends, then every group I belong to (groups appear once plan 6 lands); `PostDetailFeature` adds comment, react and delete. Each emits `publish(RecordEnvelope)` upward.

- [ ] Reducer tests: posting trims, signs in the chosen scope, clears the text and shows the post at the top at once; empty and 5,001-character text is refused; audience default is Friends; `fitsOnePacket` flips at the real boundary; comment and reaction publish in the post's scope; delete publishes a retract and removes the item.
- [ ] Scenarios on `SocialWorld`, with the matrix written first in `docs/testing/post-scenarios.md`: a Friends post is seen by a friend and not by a stranger or a friend-of-friend; a Public post is seen by a friend at once and by a stranger after they open the profile (pull of the public log); a friend's comment on my Friends post is seen by my other friends and not by the commenter's friends; a retract removes the post for everyone who had it; a post made while a friend is offline appears when they return, in time order, not at the top if older posts arrived later; cost guard, one post to N friends is N deliveries.
- [ ] Implement; pass; mutate (publish comments in the commenter's Friends scope); the comment scenario fails; revert.

### Task 3: Screens

**Files:** `SocialUI/FeedView.swift`, `PostCardView.swift`, `ComposerView.swift`, `PostDetailView.swift`; extend `ProfileView` with the timeline.

- [ ] Feed tab: a composer box at the top ("What's on your mind, <name>?") with an audience menu and Post button; below, cards with initials avatar, name (tap opens profile), audience badge, relative time, text, reaction summary and comment count; pull to refresh sends `SyncFeature.catchUp`; an empty state. Post detail lists comments (each author tappable, which is the comment-thread route to a friend request) with a comment field and reaction bar.
- [ ] Profile shows the person's timeline under their header; opening a profile triggers a pull of their public log, and of their Friends circle if I am in it.
- [ ] Build both platforms; screenshot the feed with two posts and a comment on a simulator.

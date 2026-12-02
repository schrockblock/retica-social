# Profiles and Friends Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A person can show their ID as a QR code, scan someone else's, send and accept friend requests, see their friends list and a friend's profile and friends list, and unfriend.

**Architecture:** Friendship is a pure fold over `friendRequest`, `friendAccept` and `unfriend` records in `direct` scopes. Each person owns one Friends circle whose roster is republished whenever the fold's result changes. Features talk only to `SyncFeature.publish` and the record store.

**Spec:** `docs/superpowers/specs/2026-12-01-reticasocial-design.md` (sections "Identity and address", "Friend requests").

**Depends on:** plans 1 and 2. May run alongside plan 3; it touches `SocialKernel/Friendship.swift`, `SocialKernel/ContactURI.swift`, `SocialFeatures/Friends*.swift`, `SocialFeatures/Profile*.swift`, `SocialFeatures/People.swift`, their views and tests, and adds child features to `AppFeature`.

## Global Constraints

Plans 1 and 2's, plus:

- ID format: `lxma://<32-hex lxmf.delivery address>:<128-hex public key>`, as ReticaMsgr's `ContactURI`. Parsing rejects the payload unless the key hashes to the address. A bare address without a key is refused with "This code has no key; ask them to show their ReticaSocial or ReticaMsgr code".
- QR scanning uses VisionKit `DataScannerViewController` on iOS; macOS offers paste of the URI text.
- The Friends circle of a person has `kind: .friends`, a fixed id derived as the first 16 bytes of `SHA256("friends" ‖ identity hash)`, and name "Friends".
- A friend request to oneself, to an existing friend, or a second pending request to the same person is refused locally.
- Camera usage string: "Scan a friend's ID code to send them a friend request."

## Review Focus

- Both people sending each other a request at the same time must end as friends, not as two pending requests.
- A `friendAccept` with no matching `friendRequest` from me must not create a friendship.
- After `unfriend`, a stale `friendAccept` replayed from the past must not restore the friendship (compare `issuedAt`).
- A profile for a person whose records I do not yet hold must show their ID and a "waiting for their profile" state, not an empty page.
- Scanning my own code must say so and do nothing.

---

### Task 1: Friendship fold and contact URI

**Files:** `SocialKernel/Friendship.swift`, `SocialKernel/ContactURI.swift`; tests in `Tests/SocialKernelTests/`.

**Produces:**

```swift
public struct FriendRequestBody: Codable, Equatable, Sendable { public var to: IdentityHash; public var note: String }   // note at most 140 characters
public struct FriendAcceptBody: Codable, Equatable, Sendable { public var to: IdentityHash }
public struct UnfriendBody: Codable, Equatable, Sendable { public var to: IdentityHash }

public struct FriendBook: Equatable, Sendable {
  public enum Status: Equatable, Sendable { case none, requestedByMe, requestedByThem, friends }
  public func status(of other: IdentityHash) -> Status
  public var friends: Set<IdentityHash>
  public var incoming: [IdentityHash]; public var outgoing: [IdentityHash]
  public static func rebuild(me: IdentityHash, from records: [RecordEnvelope]) -> FriendBook
}
public enum FriendsCircle { public static func id(of owner: IdentityHash) -> CircleID }
public struct ContactID: Equatable, Sendable { public var identity: IdentityHash; public var publicKey: Data
  public init?(uri: String); public var uri: String }
```

Fold rule per pair, over records ordered by `issuedAt`: a request from each side, or a request then an accept from the other side, gives `friends`; an `unfriend` from either side resets to `none` and ignores every earlier record.

- [ ] Tests first, as a table of record sequences to status: each single record; request then accept; crossed requests; accept without request; unfriend then stale accept; unfriend then fresh request and accept. `ContactID`: round trip; key not matching address; bare address; `lxmf://` prefix; garbage.
- [ ] Implement; pass; mutate (treat any accept as friendship; skip the key check); fail; revert.

### Task 2: FriendsFeature

**Files:** `SocialFeatures/FriendsFeature.swift`, `SocialFeatures/People.swift`; tests `Tests/SocialFeaturesTests/FriendsFeatureTests.swift`, scenarios in `FriendScenarios.swift`.

**Produces:** `@Reducer struct FriendsFeature` with `State { me; book: FriendBook; people: People }` and actions `sendRequest(ContactID or IdentityHash)`, `accept(IdentityHash)`, `ignore(IdentityHash)`, `unfriend(IdentityHash)`, `recordsStored([RecordEnvelope])`; it emits `publish(RecordEnvelope)` for the parent to forward to `SyncFeature`, and after any change to `book.friends` publishes a new Friends roster with `revision + 1` and tells `SyncFeature` the new friend set. `People` is a fold of the latest `profile` record per author giving `name(of:)`, falling back to the first 8 hex characters of the ID.

- [ ] Reducer tests for each action, including the three local refusals.
- [ ] Scenarios on `SocialWorld` (extend `Phone` with `requestFriend`, `accept`, `isFriends(with:)`, `friendsList(of:)`): request and accept makes both see each other as friends; crossed requests; request while the recipient is offline arrives when they return; after friendship each sees the other's friends list; after unfriend neither does, and the removed person is refused a pull of the Friends circle; a stranger never sees a Friends roster. Add these rows to `docs/testing/audience-scenarios.md` or a new `friend-scenarios.md`.
- [ ] Implement; pass; mutate (do not republish the roster on unfriend); the refusal scenario fails; revert.

### Task 3: Profile, QR and friends screens

**Files:** `SocialFeatures/ProfileFeature.swift`, `SocialUI/ProfileView.swift`, `FriendsView.swift`, `MyCodeView.swift`, `QRScannerView.swift`, `QRCodeImage.swift`; project build setting `INFOPLIST_KEY_NSCameraUsageDescription`.

- [ ] `ProfileFeature`: state is a person's ID, profile record, friendship status and, when readable, their friends list; actions add friend, accept, unfriend, edit own profile (name, bio). `TestStore` tests for the button shown per status and for editing publishing a new profile record.
- [ ] Friends tab: sections Requests (accept, ignore), Friends (tap opens profile), and toolbar buttons "My code" and "Scan". Any person row anywhere opens `ProfileView`, which carries the Add Friend button; that is the single route for requests from friends lists, and later from groups and comments.
- [ ] `MyCodeView` shows the QR (CoreImage `qrCodeGenerator`) and copyable text. `QRScannerView` wraps `DataScannerViewController`; adapt ReTiCAMsgr's `QRScannerView.swift` and `QRCodeImage.swift` (read-only source at `/Users/ell/development/ios/apps/ReTiCAMsgr/ReTiCAMsgr/`).
- [ ] Build both platforms; on a simulator confirm by screenshot: My code renders; pasting a second identity's URI sends a request that appears as "Requested".

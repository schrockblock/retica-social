# Save-failure scenarios

"If something I did can't be saved, I am told, nobody is sent it, and I can try again or let it go."

Tests: `SaveFailureScenarios` over `AppWorld`, with `PhoneDisk` under each phone's record store.
Design: `SyncFeature.saveAndSend` stores a record of mine before anything is sent. What could not be
stored is kept in `SyncFeature.State.unsaved`, and `AppFeature.State.unsavedNotice` is the alert
(`UnsavedAlert` in `AppView.swift`).

Before 2026-12-15 a failed save was silent, and the record was still sent: friends got a post its
author's phone did not have.

## Matrix

Dimension one: what I did, with the disk full.

| What I did | Told, not sent, told again if it fails again, goes out once saved | Let go: leaves my screens, never goes out |
|---|---|---|
| post to Friends, Public, a group (feed composer), a group (its page), with photos | `whatCantBeSavedIsToldNotSentAndGoesOutWhenItCanBe` | `whatILetGoLeavesMyScreensAndNeverGoesOut` |
| comment, reaction | same | same |
| delete a post | `aDeletionThatCantBeSavedIsTold` (retry) | same test: the post comes back |
| first ever Friends post (writes the Friends list too) | `aFirstFriendsPostThatCantBeSavedIsOneNoticeAndSurvivesARestartOnceSaved` | none |
| remove a group member | `removingAMemberThatCantBeSavedStillReachesThemWhenTriedAgain` | none: see Gaps |
| friend request, accept, unfriend, new group, join, leave, ban, invite, profile edit | none: the same path as removing a member | none |
| my name at onboarding | n/a: `OnboardingFeature` stores it itself and shows its own error | n/a |

Dimension two: why it was not saved.

| Why | Test |
|---|---|
| the store fails | the rows above |
| Sync refuses it | `aRefusedPostIsToldAndCanBeLetGo` |
| the stored lists cannot be read at launch | `aPostMadeWhileMyListsCantBeReadIsTold` (retry and let go) |

Dimension three: how many at once. One: above. Several: `severalFailuresAreOneNotice`.

## Cost

| What | Bound | Test |
|---|---|---|
| a failed save | one attempt per tap, none by itself; nothing sent | `costGuardAFailedSaveIsNotRetriedByItself` |

## Checked against broken code (2026-12-15)

- Failures ignored and the record sent anyway, as before: all nine tests fail.
- Letting go leaves the records on screen: the let-go cases fail (posts, comment, reaction,
  deletion, refused, unreadable lists).
- Trying again works out who to send to from the changed book: the member-removal test fails.

## Gaps

- What is unsaved lives in memory: quitting the app loses it, as the alert says.
- "Not Now" on a change that is not a post leaves it in effect on screen until the app quits; it is
  not undone.
- A failed block, outbox row or photo fetch is still silent. (A photo that cannot be stored when I
  post it already shows an error in the composer.)
- If every record is unreadable at launch the feed is empty and nothing says why.
- `PhoneDisk` models an error from the record store only, not a real full disk, where the outbox and
  photo files would fail too.
- The alert itself is not in these tests. Seen by hand in the iOS 27.2 simulator on 2026-12-15, with
  a trigger making the database refuse records: it appears for a post and, on the post's page, for a
  comment; Try Again brings it back while saving fails and saves the post once it can; Discard
  removes the comment. That run found a Cancel button iOS adds beside a destructive button, which
  closed the alert and left the post looking saved; Discard is no longer marked destructive. Not
  seen: the alert over the profile sheet, "Not Now", and the Mac app.

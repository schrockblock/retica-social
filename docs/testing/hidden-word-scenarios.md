# Hidden-word scenarios

"I don't see other people's posts, comments or invitations containing a word I hid, and nothing is
lost when I change my mind."

Tests: `HiddenWordScenarios` over `AppWorld`; `HiddenWordsTests` for the matching rule.
Design: `docs/superpowers/specs/2026-12-16-hidden-words-design.md`. The rule is `HiddenWords`
(SocialNotify). It is applied in `FeedFold.hiding` (feed, group page; profiles are cut from the
feed), `GroupsFeature` (invitations, pending groups) and `NotifyJudge` (banners). The list stays on
this device.

## Matrix

Dimension one: where a hidden word turns up, in something from someone else.

| Where | Arrived before I hid the word | Arrives after | I remove the word | Test |
|---|---|---|---|---|
| post: feed and profile (Friends, Public, group) | leaves; its open page closes | never shows | back | `aPostWithAHiddenWordIsNowhereAndComesBackWhenIRemoveTheWord` |
| post: group page | leaves | never shows | back | same; page already open: `theOpenGroupPageFollowsTheList` |
| comment (Friends, Public, group) | leaves; the post and other comments stay | none: the same fold as posts | back | `aCommentWithAHiddenWordLeavesAndMyOwnWordsStay` |
| name of a public group I am invited to | none: the same list, rebuilt on every change | never shows | none | `anInvitationToAGroupNamedWithAHiddenWordIsNotShown` |
| name of a public group whose code I scanned | n/a: scanning is my own act | shows | n/a | same |
| name of a private group I am added to | none: as above | never shows | back | `beingAddedToAGroupNamedWithAHiddenWordIsNotShownUntilIRemoveTheWord` |
| name of a group I am in | stays | n/a | n/a | `aGroupIAmAlreadyInStays` |
| banner: post, post with the word past the 140 characters shown, comment, invitation | n/a | silent | shown | `noBannerShowsAHiddenWord` |

Dimension two: whose words. Other people's: above. Mine: my posts and comments stay
(`aCommentWithAHiddenWordLeavesAndMyOwnWordsStay`).

Dimension three: restart. The list and what it hides survive (`theListSurvivesARestart`). A banner
file written before this feature still loads (`aBannerFileFromBeforeHiddenWordsStillLoads`).

Dimension four: what counts as a match (`wholeWordsAndPhrasesMatch`, 35 rows). Whole word, not part
of one; capitals, accents, full-width and styled letters, invisible characters, curly apostrophes;
phrases across spaces and line breaks; entries ending in punctuation; emoji; Chinese, Japanese,
Thai, Russian, Korean.

Dimension five: what I type. 100 characters is accepted, 101 refused; blank, punctuation only and
repeats are refused with a reason (`addingTrimsPutsNewestFirstAndRefusesWhatCannotMatch`,
`aBlankRepeatedOrOverlongWordIsRefusedWithAReason`).

## Cost

| What | Bound | Test |
|---|---|---|
| changing the list | nothing sent, nothing asked for | `costGuardChangingTheListTellsNoOne` |
| hiding a post | nothing deleted: it is still stored | the first post test |
| matching | no test. Measured 2026-12-16 on a Mac, optimised: 2,000 posts of about 300 characters against 50 words, none matching, took 0.16 s (plain) and 0.31 s (accented) | none |

## Checked against broken code (2026-12-16)

- Hiding switched off, word boundaries dropped, only the first entry looked at, duplicates accepted,
  the banner file's field made required, groups I am in hidden too, and a change asking friends for
  records: all 15 tests fail.
- The list not loaded at launch: `theListSurvivesARestart` fails. My own words hidden too: the
  comment test fails.

## Known issue found here

A friend's comment or reaction on my Public post never reaches me, and they are told it wasn't
saved. Only a public log's owner may write to it (`Authorization.mayWrite`), while the design sends a
comment to the post's audience. Not caused by hidden words. Recorded in
`PostScenarios.aFriendsCommentAndReactionOnMyPublicPostReachMe`.

## Gaps

- Not looked at: photos, people's names and bios, group names on a profile's group cards and on
  groups I am in, and reactions.
- Other forms of a word ("spoilers" for "spoiler") and deliberate misspellings are not caught; each
  needs its own entry.
- A nudge carries no text, so its banner ("Ada posted in Hill Street") shows even if the post turns
  out to be hidden.
- Until Apple grants the notification-filtering permission, a silenced banner shows as "New
  activity", without the text.
- The list is not shared between my devices.
- The banner test runs the shipped judge on the file the app writes, not the real extension.
- The screen is not in these tests. Seen by hand in the iOS 27.2 simulator on 2026-12-16: adding with
  Add and with Return, the repeat message, Remove, the count on the Me tab, the list kept after a
  relaunch, and my own post with a hidden word still in the feed. Not seen: someone else's post
  leaving the feed on a real device, and the Mac app.

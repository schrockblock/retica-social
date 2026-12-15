# Reaction scenarios

What the reaction and card-button scenarios cover, what they do not, and what they found. Method:
`ReTiCA/docs/testing-philosophy.md`. Spec: `docs/superpowers/specs/2026-12-15-reactions-and-card-buttons-design.md`.
Tests: `Packages/SocialKernel/Tests/SocialFeaturesTests/ReactionScenarios.swift` (whole phones),
`Tests/SocialKernelTests/ReactionRulesTests.swift` and `FeedFoldTests.swift` (rules),
`PostDetailFeatureTests`, `FeedFeatureTests`, `GroupDetailFeatureTests` (reducers).

## The promise

> I can react to a post with any one emoji and everyone in its audience sees it, counted; nobody's
> phone can make a word or a string of emoji show up as a reaction, or wipe out a reaction already
> made by sending one; and a card's Comment button opens the post ready to type.

## The harness

`AppWorld` (see `post-scenarios.md`): one real `AppFeature` store per phone over the real in-memory
record store, the in-memory fabric and one shared clock. A phone reacts through the open post
(`reactionTapped`), which is what the five quick emoji, a chip and the "+" picker all send. A
reaction no honest app would make (text, two emoji, a long string) is signed with the phone's own
key and handed to its sync layer (`.sync(.publish)`), as `BlockScenarios` does for a blocked
person: that is the record another, modified, phone would send. The card buttons are modelled as
the actions the views send: React is `postTapped`, Comment is `commentTapped` (plan, lane
"screens"). Assertions read the feed's and the group page's items (`reactions`, `myReaction`), the
open page's `focusComment`, and `ReactionBody.bar` / `summary` over what the phone holds.

### What the harness does not model

A pass says nothing about these.

- The views: that the React and Comment buttons send the actions above, that the chips are drawn
  from `bar`, that the card footer is drawn from `summary`, that `focusComment` actually brings the
  keyboard up, and the emoji picker (iOS emoji keyboard, macOS character panel). These need a
  simulator or device run (spec, "Not verifiable in the package").
- Emoji rendering: whether a sequence the rule accepts draws as one glyph on a given OS version
  (a newer ZWJ sequence on an older iOS draws as several glyphs but is still one `Character` to
  Swift 6's grapheme rules on the receiving phone; the rule is evaluated on the receiver).
- Clock skew between phones; the live mesh; relaunch.

## The matrix

Dimensions: the reaction string (valid quick five, valid other emoji of each shape, invalid of each
shape, empty); its order against the author's earlier valid reaction (later, earlier); the place
the post is opened from (feed, group page, profile); the button (card body, React, Comment);
block and retract.

### Rules (unit, `ReactionRulesTests`)

| Input | Valid? | Test |
|---|---|---|
| each of the five | yes | `theFiveAreValid` |
| flag 🇯🇵, tag flag 🏴󠁧󠁢󠁳󠁣󠁴󠁿, skin tone 👍🏽, family 👨‍👩‍👧, couple with tones 👩🏽‍❤️‍👨🏻, keycap 1️⃣ #️⃣ *️⃣, ©️ (VS16), ☝🏽, 🦄 | yes | `emojiOfEveryShapeIsValid` |
| digit alone, `#`, `*`, letter, ©/❤ without VS16 (text style), empty, space, digit + combining accent, `#` + combining accent, letter or digit + skin-tone swatch, digit + VS16 + accent, VS16 or ZWJ alone | no | `notEmojiIsInvalid` |
| one emoji / two emoji (👍👍, 🇯🇵🇫🇷, 1️⃣2️⃣) | yes / no | `twoEmojiAreInvalid` |
| one `Character` of 64 UTF-8 bytes / 65 bytes | yes / no | `sixtyFourBytesIsTheLimit` |
| long text, 500 emoji | no | `notEmojiIsInvalid`, `twoEmojiAreInvalid` |
| bar: no reactions / only the five / others by count, ties by string / zero counts | five / five / five then others / zero left out | `barIsTheFiveThenOthersByCount` |
| summary: none / one / three / more than three, ties by the five's order then string | [] 0 / 1 / 3 / top 3 and total of all | `summaryIsTheTopThreeAndTheTotal` |

### Fold (`FeedFoldTests`)

| Case | Result | Test |
|---|---|---|
| invalid reaction later than the author's valid one | ignored; valid one stands | `anInvalidReactionIsIgnoredAndTheEarlierOneStands` |
| invalid reaction with no earlier one | no reaction | same |
| empty emoji later than a valid one | removes it (unchanged) | `reactionsReplaceAndRemove`, same |
| other emoji, two people | counted under that emoji | `anyEmojiIsCounted` |

### Whole phones (`ReactionScenarios`)

| Review row | What | Seen by | Test |
|---|---|---|---|
| 1 | Bob reacts 🎉, then his phone sends a later reaction of text / two emoji / 300 characters / a bare digit / a 65-byte character | Ada and Cal: 🎉 1, nothing else; the record is stored, so the fold is what hides it | `anInvalidReactionIsNotShownAndKeepsTheEarlierOne` (5 cases) |
| 1 | the same invalid reaction with no earlier one | nobody sees a reaction | `anInvalidFirstReactionShowsNothing` |
| 3 | Bob reacts with an emoji outside the five (🦄, 🇯🇵, 👍🏽, 👨‍👩‍👧, 1️⃣); Ada taps its chip; Ada taps it again | count 1 on Ada and Cal, in the bar after the five; then 2 and Ada's; then 1 again | `anEmojiOutsideTheFiveIsCountedAndTappingItsChipJoins` (5 cases) |
| 4 | five people react with five different emoji, two outside the five | card summary is three emoji and 5, on every phone | `manyDifferentEmojiKeepTheSummaryToThreeAndATotal` |
| 5 | Comment button on a feed card / on a group card | the post's page opens, field focused | `theCommentButtonOpensThePostWithTheFieldFocused` (feed, group) |
| 5 | React button / card body on a feed card / group card | the post's page opens, field not focused | `theReactButtonAndTheCardOpenThePostWithoutFocus` (feed, group) |
| 5 | comment typed after the Comment button | reaches the audience | `theCommentButtonOpensThePostWithTheFieldFocused` |
| block | Ada blocks Bob, a co-member; Bob reacts 🦄, Cal 🦊 | Ada: 🦊 1 only; Cal: both | `aBlockedPersonsEmojiOutsideTheFiveIsHidden` |
| retract | Bob reacts 🎉 then 🦄, then retracts the 🦄 record | Ada: 🎉 1 again | `retractingAnEmojiOutsideTheFiveBringsBackTheEarlierOne` |
| retract | Ada deletes her post that carries 🦄 | gone for Bob and Cal | same |
| profile | a profile's card | n/a: a profile's cards do not open their post (`ProfileFeature` has no post page and `ProfileView` passes no tap), so the spec leaves the profile alone | none |

### Reducers

| Case | Result | Test |
|---|---|---|
| `reactionTapped` with an emoji outside the five | published | `anyValidEmojiIsPublished` |
| `reactionTapped` with text, two emoji, empty | nothing published | `anInvalidReactionIsNotPublished` |
| `commentTapped` / `postTapped` (feed and group) | page open, `focusComment` true / false | `commentTappedOpensThePostWithTheFieldFocused` (both features) |
| `commentTapped` for a post not in the list | nothing opens | same |
| `focusComment` binding | set and cleared | `focusCommentIsBindable` |

## Mutation runs (2026-12-15)

Both batches were reverted from copies; the suites were green before and after.

| Mutation (one batch) | Tests that failed |
|---|---|
| `isValidEmoji` inverted; `bar` sorts others lowest count first; `summary` takes four and counts distinct emoji as the total; `openPost` inverts `focusComment` (feed and group); `focusComment` defaults to true | every new test: all rules cases (28 of 28 invalid strings, every valid shape, 64/65 bytes, bar, summary), the fold tests, `anyValidEmojiIsPublished`, `anInvalidReactionIsNotPublished`, `choosingMyCurrentEmojiOutsideTheFiveAgainRemovesIt`, `focusCommentIsBindable`, both `commentTappedOpensThePostWithTheFieldFocused`, and every `ReactionScenarios` case |
| Fold guard removed; `reactionTapped` back to the five only | `anInvalidReactionIsIgnoredAndTheEarlierOneStands` (5), `anyValidEmojiIsPublished` (5), `choosingMyCurrentEmojiOutsideTheFiveAgainRemovesIt`, and in `ReactionScenarios` rows 1 (10 cases), 3 (5), 4, block and retract. `anyEmojiIsCounted` and `anInvalidReactionIsNotPublished` pass here as they should (the five are still valid; the five refuse text) and fail in the first batch |

## Known issues

None found.

## Departures from the spec's wording

The spec's third clause ("more than one scalar and its first has `isEmoji`") would accept a digit,
`#` or `*` followed by any combining mark ("1́") or a skin-tone swatch ("1🏽"), and its first clause
("some scalar has `isEmojiPresentation`") would accept a letter with a swatch ("a🏽"). Both read as
text, which the anti-goal forbids and the spec's own "plain digits, `#`, `*` and letters are not
emoji" excludes. So the first scalar must be an emoji, and an ASCII first scalar counts only as
`x VS16`, `x keycap` or `x VS16 keycap`. Every shape the spec names (flags, skin tones, families,
keycaps) is still valid.

## Gaps

- The views and the picker (above). The plan's "After both" step runs them on a simulator or phone.
- A reaction is valid or not by the receiving phone's Unicode tables (`Unicode.Scalar.Properties`
  and grapheme breaking of the Swift runtime it runs). Two phones on different OS versions could
  disagree about a brand-new emoji; nothing here models two runtimes.
- A text-style ❤ (U+2764 without VS16) sent by another app is not shown. The app itself sends
  "❤️" with VS16. Recorded, not changed: the spec's rule says so.
- A non-ASCII emoji with a combining mark ("©́") is one character of two scalars with an emoji
  first, so it is valid by the spec's third clause. Not tightened: no shape the spec names needs it
  removed, and it draws as the emoji with a mark.
- "1" followed by VS16 alone (no keycap) is valid by the spec's rule (it is a Unicode emoji
  presentation sequence); asserted as valid in `emojiOfEveryShapeIsValid`.
- No cost guard: a reaction is one record, as before; this change adds no traffic. The existing
  `costGuardOneShortFriendsPostIsNDeliveriesAndNoPulls` is unchanged.
- No clock skew, relaunch or live-mesh run.

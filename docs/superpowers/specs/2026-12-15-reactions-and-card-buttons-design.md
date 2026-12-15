# Any-emoji reactions and card buttons: design

Status: approved by the owner as presented (2026-12-15).

## Intent

Reactions and comments exist, but only on a post's own page, and a card in a list gives no hint of them. Reactions are limited to five emoji. The owner wants buttons on the card that lead to the post's page, and reactions with any emoji.

## What the owner decided

- A "React" and a "Comment" button on the post card. Both only open the post's page. Comment also focuses the comment field so the keyboard comes up.
- A person can react with any emoji.

## Goals

- Every card that can open its post shows the two buttons, including a post nobody has reacted to yet.
- On the post's page: the five quick emoji, a chip with a count for every other emoji in use on that post (tap to react the same), and a "+" that lets the person choose any emoji.
- One reaction per person per post, as today: a new one replaces it, the same one again removes it.
- A received reaction counts only when it is exactly one emoji.

## Non-goals

Reacting from the card itself, reacting to comments, replies to a comment, a list of who reacted, photos in comments, a built-in emoji grid.

## Anti-goals

- Text shown as a reaction. Today the fold shows whatever string a `reaction` record carries.
- A card footer that grows without bound when many different emoji are used.

## Approaches

1. **System emoji keyboard behind a "+" (chosen).** No emoji data to ship; search, skin tones and recents come with it. On macOS the system character panel. Cost: opening the keyboard straight to emoji relies on a UIKit text-field override, which can only be confirmed on a device.
2. A built-in grid with categories. Full control and testable in the package, but needs an emoji list and names for search, and has no skin tones without more work.
3. A third-party picker. A new dependency for one button.

## Rules (calls unless marked)

- **Valid emoji.** A string that is exactly one `Character`, at most 64 UTF-8 bytes, and is an emoji: some scalar has `isEmojiPresentation`, or a scalar with `isEmoji` is followed by U+FE0F or U+20E3, or the character has more than one scalar and its first has `isEmoji` (flags, families, skin tones). Plain digits, `#`, `*` and letters are not emoji.
- **Receiving.** `FeedFold` leaves out a `reaction` record whose emoji is neither empty nor valid, as if it had never arrived, so the author's earlier reaction stands.
- **Sending.** `PostDetailFeature.reactionTapped` accepts any valid emoji, no longer only the five.
- **Order on the post's page.** The five quick emoji in their fixed order, then every other emoji in use on the post by count (highest first; ties by the string).
- **Card summary.** The three most-used emoji (ties: the five's order first, then by the string) followed by the total number of reactions, e.g. "👍 ❤️ 🎉 12". The comment count is unchanged.
- **Buttons.** Shown under the summary line on a card that can open its post (feed, group page, and a profile if its cards open posts; if they do not, say so and leave the profile alone). Not shown on the post's own page. Whole button is the tap target.
- **Banners, sync, spread, block and retract** are unchanged.

## Left to the builder

The look of the buttons within the house style (early Facebook: plain links, one blue accent), the "+" glyph, how the picker is dismissed, accessibility identifiers.

## Not verifiable in the package

The emoji keyboard opening, the macOS panel, and focus bringing the keyboard up. These need a simulator or device run.

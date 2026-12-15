# Any-emoji reactions and card buttons: implementation plan

**Goal:** Cards get React and Comment buttons that open the post's page; reactions take any single emoji.

**Spec:** `docs/superpowers/specs/2026-12-15-reactions-and-card-buttons-design.md`

**Architecture:** Rules live in `SocialKernel` (pure, tested). Features carry one new piece of state (focus the comment field) and one new action per list. Views add buttons and a system emoji picker.

## Global constraints

- `/tmp/ReticaSocial/agent-rules.md` binds every lane.
- No new package dependency. No new record kind, no wire change: `ReactionBody` is unchanged on the wire.
- Tests first; three-step mutation verification on every new or changed test.

## Review focus

1. A reaction of text, two emoji, or a very long string from another phone is not shown and does not erase the author's earlier valid reaction.
2. Flags, skin tones, families and keycaps count as one emoji; a digit alone does not.
3. An emoji outside the five, sent by one phone, shows with the right count on another, and tapping its chip joins it.
4. Many different emoji on one post: the card summary stays three emoji and a total.
5. Comment button opens the page with the field focused; React and a card tap do not.

## Lanes (run side by side; no shared files)

### Lane "rules": kernel, features, scenarios

Files: `Sources/SocialKernel/PostBodies.swift`, `FeedFold.swift`; `Sources/SocialFeatures/PostDetailFeature.swift`, `FeedFeature.swift`, `GroupDetailFeature.swift` (and `ProfileFeature.swift` only if profile cards open posts); their tests; a new `Tests/SocialFeaturesTests/ReactionScenarios.swift`; `AppWorld.swift` if needed; new `docs/testing/reaction-scenarios.md`.

Interfaces it produces (land these signatures first, before the bodies, so the other lane compiles):

```swift
extension ReactionBody {
    public static func isValidEmoji(_ string: String) -> Bool
    /// The five, then the other emoji in `reactions` by count (highest first; ties by string).
    public static func bar(_ reactions: [String: Int]) -> [String]
    /// The three most-used emoji and the total of all counts.
    public static func summary(_ reactions: [String: Int]) -> (emoji: [String], total: Int)
}
// PostDetailFeature.State: `public var focusComment: Bool` (init parameter, default false), bindable.
// FeedFeature.Action and GroupDetailFeature.Action: `case commentTapped(RecordID)`,
//   which opens the post's page exactly as `postTapped` does, with `focusComment: true`.
// PostDetailFeature.reactionTapped(String): accepts any `isValidEmoji`.
```

Tests: unit tests for each rule on both sides of each boundary (one emoji / two; 64 bytes / 65; flag, skin tone, family, keycap / bare digit, letter, empty); fold tests (invalid record ignored, earlier valid one stands, empty still removes); reducer tests; whole-phone scenarios from the Review focus rows 1, 3 and 5 plus block and retract with a non-standard emoji. Matrix first, in `reaction-scenarios.md`, with gaps published.

### Lane "screens": views

Files: `Sources/SocialUI/PostCardView.swift`, `PostDetailView.swift`, `FeedView.swift`, `GroupDetailView.swift` (and `ProfileView.swift` on the same condition), new `Sources/SocialUI/EmojiPicker.swift`.

- `PostCardView` gains `onReact: (() -> Void)? = nil, onComment: (() -> Void)? = nil`; the button row shows when either is set; the footer uses `ReactionBody.summary`. Feed and group views pass `onReact` → `.postTapped(id)`, `onComment` → `.commentTapped(id)`.
- `PostDetailView`: the bar is `ReactionBody.bar(store.item.reactions)` in a sideways scroll, then "+"; the comment field's focus is `store.focusComment`.
- `EmojiPicker.swift`: iOS, a hidden `UITextField` whose `textInputMode` is the emoji mode, reporting the first valid emoji typed and resigning; macOS, `NSApp.orderFrontCharacterPalette` with a field that receives the character.
- Tappable rows and buttons follow the house rule (`.frame(maxWidth: .infinity…)`, `.contentShape(Rectangle())`).
- Verify: iOS Simulator build of the app scheme, and macOS build of the package.

### After both

Full suite, device build, install, and a run on the simulator or phone for what the package cannot show.

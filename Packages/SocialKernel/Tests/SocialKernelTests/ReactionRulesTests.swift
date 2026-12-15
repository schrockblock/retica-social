import Foundation
import Testing
@testable import SocialKernel

/// The reaction rules (spec "Rules", `docs/testing/reaction-scenarios.md`): what counts as one
/// emoji, the order of the post page's bar, and the card's summary.
@Suite struct ReactionRulesTests {
    // MARK: - Valid emoji

    @Test(arguments: ReactionBody.choices)
    func theFiveAreValid(_ emoji: String) {
        #expect(ReactionBody.isValidEmoji(emoji))
    }

    @Test(arguments: [
        "🦄", "🎉",
        "🇯🇵",                                                           // flag (regional indicators)
        "🏴\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F}",      // tag flag (Scotland)
        "👍🏽", "\u{261D}\u{1F3FD}",                                      // skin tones (☝🏽: text-default base)
        "👨‍👩‍👧", "👩🏽‍❤️‍👨🏻",                                                   // families and couples (ZWJ)
        "1\u{FE0F}\u{20E3}", "#\u{FE0F}\u{20E3}", "*\u{FE0F}\u{20E3}",  // keycaps
        "1\u{20E3}",                                                    // keycap without VS16
        "\u{00A9}\u{FE0F}", "\u{2764}\u{FE0F}",                         // text-default with VS16
        "1\u{FE0F}",                                                    // digit with VS16 (an emoji presentation sequence)
    ])
    func emojiOfEveryShapeIsValid(_ emoji: String) {
        #expect(ReactionBody.isValidEmoji(emoji))
    }

    @Test(arguments: [
        "", " ", "1", "0", "9", "#", "*", "a", "Z", "é", "lol",
        "\u{00A9}", "\u{2764}",                 // text-default without VS16
        "1\u{0301}", "#\u{0301}", "*\u{0301}",  // one character, first scalar is an ASCII "emoji"
        "a\u{FE0F}",                            // a letter is not emoji even with VS16
        "a\u{1F3FD}", "1\u{1F3FD}", "#\u{1F3FD}", // a letter or digit with a skin-tone swatch
        "1\u{FE0F}\u{0301}",                    // a digit with VS16 and more
        "\u{FE0F}", "\u{200D}",                 // a selector or joiner alone
        String(repeating: "a long reaction ", count: 20),
    ])
    func notEmojiIsInvalid(_ string: String) {
        #expect(!ReactionBody.isValidEmoji(string))
    }

    @Test(arguments: [
        "👍👍", "🇯🇵🇫🇷", "1\u{FE0F}\u{20E3}2\u{FE0F}\u{20E3}", "👍 ", " 👍", "👍a",
        String(repeating: "🎉", count: 500),
    ])
    func twoEmojiAreInvalid(_ string: String) {
        #expect(!ReactionBody.isValidEmoji(string))
    }

    /// One `Character` either side of the 64-byte limit: 👍 and combining marks (which stay in its
    /// grapheme cluster).
    @Test func sixtyFourBytesIsTheLimit() {
        let sixtyFour = "👍" + String(repeating: "\u{0301}", count: 30)
        let sixtyFive = "👍" + String(repeating: "\u{0301}", count: 29) + "\u{20D0}"
        #expect(sixtyFour.count == 1 && sixtyFour.utf8.count == 64)
        #expect(sixtyFive.count == 1 && sixtyFive.utf8.count == 65)
        #expect(ReactionBody.isValidEmoji(sixtyFour))
        #expect(!ReactionBody.isValidEmoji(sixtyFive))
    }

    // MARK: - The post page's bar

    @Test func barIsTheFiveThenOthersByCount() {
        let five = ReactionBody.choices
        #expect(ReactionBody.bar([:]) == five)
        #expect(ReactionBody.bar(["👍": 3, "😢": 1]) == five)
        #expect(ReactionBody.bar(["🦄": 2, "🎉": 5, "🦊": 2, "👍": 1]) == five + ["🎉", "🦄", "🦊"])
        #expect(ReactionBody.bar(["🦊": 1, "🦄": 0]) == five + ["🦊"])
    }

    // MARK: - The card's summary

    @Test func summaryIsTheTopThreeAndTheTotal() {
        func check(_ reactions: [String: Int], _ emoji: [String], _ total: Int,
                   sourceLocation: SourceLocation = #_sourceLocation) {
            let summary = ReactionBody.summary(reactions)
            #expect(summary.emoji == emoji, sourceLocation: sourceLocation)
            #expect(summary.total == total, sourceLocation: sourceLocation)
        }
        check([:], [], 0)
        check(["🦄": 1], ["🦄"], 1)
        check(["👍": 2, "❤️": 1, "🦄": 4], ["🦄", "👍", "❤️"], 7)
        // Ties: the five's order first, then by the string; the fifth one still counts in the total.
        check(["🦄": 2, "😢": 2, "👍": 2, "🎉": 2, "🦊": 1], ["👍", "😢", "🎉"], 9)
        check(["🦄": 3, "🎉": 3, "🦊": 3, "🐙": 3], ["🎉", "🐙", "🦄"], 12)
        check(["🦄": 0, "👍": 1], ["👍"], 1)
    }
}

import Foundation
import Testing
@testable import SocialNotify

/// The matching rule of `HiddenWords`, both sides of each boundary
/// (`docs/testing/hidden-word-scenarios.md`).
@Suite struct HiddenWordsTests {
    struct Row: Sendable, CustomTestStringConvertible {
        var entry: String
        var text: String
        var hides: Bool
        init(_ entry: String, _ text: String, _ hides: Bool) {
            (self.entry, self.text, self.hides) = (entry, text, hides)
        }
        var testDescription: String { "\(entry) in \(text): \(hides)" }
    }

    @Test(arguments: [
        // Whole words.
        Row("spoiler", "spoiler", true),
        Row("spoiler", "A spoiler, sorry", true),
        Row("spoiler", "(spoiler)", true),
        Row("spoiler", "#spoiler", true),
        Row("spoiler", "the spoiler's here", true),
        Row("spoiler", "spoilers ahead", false),
        Row("ass", "first class", false),
        Row("ass", "assume", false),
        Row("ass", "class ass", true),       // a later whole word after a partial one
        Row("5", "15 people", false),
        Row("5", "5 people", true),
        // Capitals, accents, width, styled letters.
        Row("Spoiler", "SPOILER", true),
        Row("cafe", "the Café", true),
        Row("café", "the cafe", true),
        Row("cafe", "cafe\u{301} open", true),
        Row("spoiler", "ｓｐｏｉｌｅｒ", true),
        Row("spoiler", "𝐬𝐩𝐨𝐢𝐥𝐞𝐫", true),
        Row("spoiler", "spoi\u{200B}ler", true),
        Row("don't", "I don’t know", true),
        // Phrases.
        Row("season finale", "the season  finale", true),
        Row("season finale", "season\nfinale", true),
        Row("season finale", "finale season", false),
        Row("season finale", "season finales", false),
        // Edges that are not letters.
        Row("c++", "I like C++ a lot", true),
        Row("c++", "grade c", false),
        Row("🍆", "dinner🍆time", true),
        Row("❤️", "I ❤ this", true),
        // Other scripts.
        Row("政治", "今日の政治ニュース", true),
        Row("政治", "今日の天気", false),
        Row("การเมือง", "ข่าวการเมืองวันนี้", true),
        Row("ばか", "はか", false),             // not an accent: another word
        Row("политика", "Политика сегодня", true),
        Row("мой", "мои", false),
        Row("정치", "정치 뉴스", true),
        Row("정치", "정치인", false),
    ])
    func wholeWordsAndPhrasesMatch(_ row: Row) {
        #expect(HiddenWords([row.entry]).match(row.text) == row.hides)
    }

    @Test func anEmptyListMatchesNothing() {
        #expect(!HiddenWords().match("anything"))
        #expect(!HiddenWords(["spoiler"]).match(""))
    }

    @Test func anyEntryOfSeveralMatches() {
        let words = HiddenWords(["one", "two"])
        #expect(words.match("number two"))
        #expect(words.match("number one"))
        #expect(!words.match("number three"))
    }

    @Test func addingTrimsPutsNewestFirstAndRefusesWhatCannotMatch() {
        var words = HiddenWords()
        #expect(words.add("  season   finale ") == .added)
        #expect(words.add("Café") == .added)
        #expect(words.entries == ["Café", "season finale"])
        #expect(words.add("CAFE") == .duplicate)
        for blank in ["", "   ", "\n", "...", " . ", "\u{200B}"] { #expect(words.add(blank) == .empty) }
        #expect(words.add(String(repeating: "a", count: 101)) == .tooLong)
        #expect(words.add(String(repeating: "a", count: 100)) == .added)
        #expect(words.entries.count == 3)
        // Kept and read back in the same order.
        #expect(HiddenWords(words.entries) == words)
        words.remove("Café")
        #expect(!words.match("café"))
        #expect(words.match("season finale"))
    }

    /// The previous version's file has no `hiddenWords`: it must still load, or every banner
    /// would lose its detail until the app is next opened.
    @Test func aBannerFileFromBeforeHiddenWordsStillLoads() throws {
        let words = NotifySnapshot(me: Data(count: 16), hiddenWords: ["spoiler"])
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(words)) as? [String: Any])
        #expect(json["hiddenWords"] as? [String] == ["spoiler"])
        json["hiddenWords"] = nil
        let old = try JSONDecoder().decode(NotifySnapshot.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(old == NotifySnapshot(me: Data(count: 16)))
    }
}

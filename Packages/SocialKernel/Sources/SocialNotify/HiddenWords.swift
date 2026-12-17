import Foundation

/// The words and phrases I chose to hide, newest first, and the rule for whether a text contains
/// one. Local to this device. Here rather than in SocialKernel because the notification extension
/// applies it too (`NotifyJudge`).
///
/// The rule: a whole word or phrase, ignoring capitals, accents on Latin and Greek letters, and
/// character width. A boundary is needed only where the entry's own edge is a letter or digit, so
/// "C++", "#tag" and an emoji match wherever they stand. Scripts written without spaces between
/// words have no boundary to look for, so there any occurrence counts.
public struct HiddenWords: Equatable, Sendable {
    /// The longest entry accepted, in characters.
    public static let maxLength = 100

    /// As typed (trimmed, spaces collapsed), newest first.
    public private(set) var entries: [String]
    /// `entries` in comparable form, in the same order.
    private var folded: [[Character]]

    /// Keeps the entries `add` would accept, in this order.
    public init(_ entries: [String] = []) {
        self.entries = []
        folded = []
        for entry in entries.reversed() { add(entry) }
    }

    public var isEmpty: Bool { entries.isEmpty }

    public enum Added: Equatable, Sendable {
        case added
        /// Nothing in it to look for: blank, or only punctuation.
        case empty
        case tooLong
        /// Listed already, perhaps with other capitals or accents.
        case duplicate
    }

    @discardableResult
    public mutating func add(_ text: String) -> Added {
        let entry = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let form = Self.fold(entry)
        guard form.contains(where: { !$0.isWhitespace && !$0.isPunctuation }) else { return .empty }
        guard entry.count <= Self.maxLength else { return .tooLong }
        guard !folded.contains(form) else { return .duplicate }
        entries.insert(entry, at: 0)
        folded.insert(form, at: 0)
        return .added
    }

    public mutating func remove(_ entry: String) {
        guard let index = entries.firstIndex(of: entry) else { return }
        entries.remove(at: index)
        folded.remove(at: index)
    }

    /// Whether `text` contains a listed word or phrase.
    public func match(_ text: String) -> Bool {
        guard !folded.isEmpty, !text.isEmpty else { return false }
        let form = Self.fold(text)
        return folded.contains { Self.contains($0, in: form) }
    }

    private static func contains(_ entry: [Character], in text: [Character]) -> Bool {
        guard let first = entry.first, let last = entry.last, entry.count <= text.count else { return false }
        for start in 0...(text.count - entry.count) where text[start] == first {
            let end = start + entry.count
            guard text[start..<end].elementsEqual(entry) else { continue }
            if start > 0, joins(text[start - 1], first) { continue }
            if end < text.count, joins(last, text[end]) { continue }
            return true
        }
        return false
    }

    /// Whether two neighbouring characters belong to one word, so no boundary lies between them.
    private static func joins(_ a: Character, _ b: Character) -> Bool {
        isWordCharacter(a) && isWordCharacter(b) && !isUnspaced(a) && !isUnspaced(b)
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }

    /// Thai, Lao, Burmese, Khmer, kana and Han.
    private static func isUnspaced(_ character: Character) -> Bool {
        guard let value = character.unicodeScalars.first?.value else { return false }
        switch value {
        case 0x0E00...0x0EFF, 0x1000...0x109F, 0x1780...0x17FF, 0x3005...0x3007, 0x3040...0x30FF,
             0x31F0...0x31FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x3FFFF:
            return true
        default:
            return false
        }
    }

    /// The comparable form: compatibility characters made plain, lowercase, no accents on Latin and
    /// Greek letters, curly apostrophes straight, invisible characters gone, spaces collapsed.
    private static func fold(_ text: String) -> [Character] {
        // Plain ASCII, most text, needs none of the Unicode work.
        if text.utf8.allSatisfy({ $0 < 0x80 }) { return collapse(text.lowercased()) }
        var scalars = String.UnicodeScalarView()
        var baseTakesAccents = false
        for scalar in text.decomposedStringWithCompatibilityMapping.lowercased()
            .decomposedStringWithCompatibilityMapping.unicodeScalars {
            switch scalar.value {
            case 0x00AD, 0x200B, 0x2060, 0xFEFF, 0xFE0E, 0xFE0F:
                continue    // soft hyphen, zero-width space, word joiner, BOM, emoji/text style
            case 0x2018, 0x2019, 0x02BC:
                scalars.append("'")
                baseTakesAccents = false
            default:
                if scalar.properties.generalCategory == .nonspacingMark {
                    if !baseTakesAccents { scalars.append(scalar) }
                } else {
                    baseTakesAccents = scalar.properties.isAlphabetic && scalar.value < 0x0400
                    scalars.append(scalar)
                }
            }
        }
        return collapse(String(scalars).precomposedStringWithCanonicalMapping)
    }

    private static func collapse(_ text: String) -> [Character] {
        var out: [Character] = []
        out.reserveCapacity(text.utf8.count)
        for character in text {
            if character.isWhitespace {
                if let last = out.last, last != " " { out.append(" ") }
            } else {
                out.append(character)
            }
        }
        if out.last == " " { out.removeLast() }
        return out
    }
}

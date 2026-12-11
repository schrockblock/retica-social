import Foundation

/// What this phone knows about one blob it holds (a row of the blob store).
public struct BlobRow: Equatable, Sendable {
    public var id: BlobID
    public var size: Int
    /// The tier's name in the post ("thumb", "screen", "full", or one a later version adds).
    public var tier: String
    /// I authored the post it belongs to: never evicted.
    public var mine: Bool
    /// The author of the post it came with.
    public var author: IdentityHash
    /// When it was last on screen, milliseconds since 1970; 0 when never.
    public var lastShown: UInt64

    public init(id: BlobID, size: Int, tier: String, mine: Bool, author: IdentityHash, lastShown: UInt64) {
        self.id = id
        self.size = size
        self.tier = tier
        self.mine = mine
        self.author = author
        self.lastShown = lastShown
    }
}

/// Whom to ask for a blob and which blobs to drop. Pure: the same inputs always give the same
/// answer.
public enum BlobRules {
    /// Whom to ask for `blob`, in order. Never `me`, never a blocked person, nobody twice.
    ///
    /// `readers` is everyone who may read the post's scope, me and the author included when they
    /// are. With more than `limits.authorFirstUpTo` readers: `source` (the peer the post came
    /// from, which may hold the thumbnail and is usually not the author), then up to
    /// `limits.otherCandidates` other readers, then `author`. With that many readers or fewer:
    /// `author` first (it certainly holds the file and the load is small), then `source`, then the
    /// others.
    ///
    /// The others are the readers with the lowest `SHA256(blob ‖ me ‖ reader)`, ascending, so
    /// different phones ask different people for the same blob.
    public static func candidates(blob: BlobID, source: IdentityHash?, author: IdentityHash,
                                  readers: Set<IdentityHash>, me: IdentityHash, blocked: Set<IdentityHash>,
                                  limits: MediaLimits) -> [IdentityHash] {
        var taken = blocked.union([me, author])
        if let source { taken.insert(source) }
        let others = Spread.lowest(limits.otherCandidates, of: readers, skipping: taken,
                                   prefix: [blob, me.bytes])
        let first: [IdentityHash?] = readers.count <= limits.authorFirstUpTo ? [author, source] : [source]
        let last: [IdentityHash] = readers.count <= limits.authorFirstUpTo ? [] : [author]
        var seen = blocked.union([me])
        return (first.compactMap { $0 } + others + last).filter { seen.insert($0).inserted }
    }

    /// The blobs to delete so that other people's bytes fit `budget`, in the order to delete them;
    /// empty when they already fit (a total equal to the budget fits). Never a blob with `mine`,
    /// and my own blobs do not count against the budget.
    ///
    /// Order: blobs of `blockedAuthors` first; then `full` before `screen` before `thumb` (a tier
    /// name this version does not know goes with `full`); within a tier the least recently shown
    /// first; ties by id. Deleting stops as soon as what is left fits.
    public static func evictions(_ rows: [BlobRow], blockedAuthors: Set<IdentityHash>, budget: Int) -> [BlobID] {
        let others = rows.filter { !$0.mine }
        var total = others.reduce(0) { $0 + $1.size }
        guard total > budget else { return [] }
        func tierRank(_ tier: String) -> Int {
            switch tier {
            case "thumb": 2
            case "screen": 1
            default: 0
            }
        }
        func key(_ row: BlobRow) -> (Int, Int, UInt64) {
            (blockedAuthors.contains(row.author) ? 0 : 1, tierRank(row.tier), row.lastShown)
        }
        let ordered = others.sorted { a, b in
            let ka = key(a), kb = key(b)
            if ka != kb { return ka < kb }
            return a.id.lexicographicallyPrecedes(b.id)
        }
        var evicted: [BlobID] = []
        for row in ordered where total > budget {
            evicted.append(row.id)
            total -= row.size
        }
        return evicted
    }
}

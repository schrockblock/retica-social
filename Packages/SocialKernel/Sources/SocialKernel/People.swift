import Foundation

/// The latest `profile` record per author, and the names to show for people.
///
/// A profile counts only in its author's own public log. The latest by `issuedAt` wins, ties
/// broken by the larger record id, so every node folding the same records agrees.
public struct People: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public var profile: ProfileBody
        public var issuedAt: UInt64
        public var id: RecordID
    }

    public private(set) var entries: [IdentityHash: Entry] = [:]

    public init() {}

    public static func rebuild(from records: [RecordEnvelope]) -> People {
        var people = People()
        people.add(records)
        return people
    }

    /// Folds more records in. Order does not matter.
    public mutating func add(_ records: [RecordEnvelope]) {
        for envelope in records {
            guard envelope.kind == .profile,
                  envelope.scope == .publicLog(envelope.author),
                  let record = envelope.decode(ProfileBody.self)
            else { continue }
            if let current = entries[envelope.author],
               (current.issuedAt, current.id) >= (envelope.issuedAt, envelope.id) {
                continue
            }
            entries[envelope.author] = Entry(profile: record.body, issuedAt: envelope.issuedAt, id: envelope.id)
        }
    }

    public func profile(of person: IdentityHash) -> ProfileBody? {
        entries[person]?.profile
    }

    /// The person's display name, or the first 8 hex characters of their ID when I hold no
    /// profile for them or its name is empty or too long.
    public func name(of person: IdentityHash) -> String {
        if let profile = entries[person]?.profile,
           let name = ProfileBody.validDisplayName(profile.displayName) {
            return name
        }
        return Self.shortID(person)
    }

    public static func shortID(_ person: IdentityHash) -> String {
        String(person.hex.prefix(8))
    }
}

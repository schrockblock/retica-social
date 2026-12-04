import Foundation

/// A public group's code: the group's `GroupPointer` plus one member to fetch it from (`via`, with
/// their key so the mesh can reach them before they announce). Shown as a QR code on the group's
/// page ("Share code"); scanning it lands as an invitation from `via`.
///
/// The text form uses the contact code's scheme (`ContactID.uri`, `lxma://`) with host `group` and
/// a query of lowercase hex fields:
///
///     lxma://group?c=<circle>&o=<owner>&n=<nonce>&v=<via's 64-byte key>&name=<percent-encoded name>
///
/// A contact code never parses as a group link (its host is a 32-hex address, never `group`), and
/// a group link never parses as a contact code (`ContactID.parse` finds no 32-hex address in it).
public struct GroupLink: Equatable, Sendable {
    public var pointer: GroupPointer
    public var via: ContactID

    public init(pointer: GroupPointer, via: ContactID) {
        self.pointer = pointer
        self.via = via
    }

    static let prefix = "lxma://group?"

    /// Unreserved URI characters (RFC 3986): everything else in the name is percent-encoded.
    private static let nameAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    public var uri: String {
        let name = pointer.name.addingPercentEncoding(withAllowedCharacters: Self.nameAllowed) ?? ""
        return Self.prefix
            + "c=" + pointer.circle.hex
            + "&o=" + pointer.owner.hex
            + "&n=" + pointer.nonce.hex
            + "&v=" + hexString(via.publicKey)
            + "&name=" + name
    }

    /// The link in `payload` (surrounding whitespace ignored, the scheme and host in any case), or
    /// nil when it is not a group link, a field is missing or malformed, `via`'s key is not a valid
    /// identity key, or the pointer is not valid (`GroupPointer.isValid`: the id must derive from
    /// owner and nonce, and the name must not be blank).
    public static func parse(_ payload: String) -> GroupLink? {
        let text = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count > prefix.count, text.prefix(prefix.count).lowercased() == prefix else { return nil }
        var fields: [String: String] = [:]
        for pair in text.dropFirst(prefix.count).split(separator: "&", omittingEmptySubsequences: false) {
            guard let equals = pair.firstIndex(of: "=") else { return nil }
            let key = String(pair[..<equals])
            guard fields[key] == nil else { return nil }
            fields[key] = String(pair[pair.index(after: equals)...])
        }
        guard let circle = fields["c"].flatMap({ CircleID(hex: $0) }),
              let owner = fields["o"].flatMap({ IdentityHash(hex: $0) }),
              let nonce = fields["n"].flatMap({ CircleNonce(hex: $0) }),
              let key = fields["v"].flatMap(parseHex),
              let via = ContactID(publicKey: key),
              let name = fields["name"]?.removingPercentEncoding
        else { return nil }
        let pointer = GroupPointer(circle: circle, owner: owner, nonce: nonce, name: name)
        guard pointer.isValid else { return nil }
        return GroupLink(pointer: pointer, via: via)
    }
}

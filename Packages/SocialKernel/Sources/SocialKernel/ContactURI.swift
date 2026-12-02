import Foundation
import ReTiCA

/// A person's ID as shown in a QR code: ReticaMsgr's `lxma://<lxmf.delivery address>:<public key>`
/// contact URI (the format Columba introduced and MeshChatX and Retichat share), so one code works
/// in both apps. Adapted from ReTiCAMsgrCore's `ContactURI`, minus the address-only forms: a
/// friend request needs the key, so a code without one is refused.
///
/// `identity` is the identity hash (the hash of `publicKey`); the `reticasocial.sync` destination
/// is derived from it, never from the lxmf address.
public struct ContactID: Equatable, Hashable, Sendable {
    public var identity: IdentityHash
    /// X25519 (32) ‖ Ed25519 (32).
    public var publicKey: Data

    public enum ParseError: Error, Equatable, Sendable {
        /// An LXMF address with no key (a bare address, `lxmf://`, `lxmf@`, or `lxma://` alone).
        case noKey
        /// A key that is malformed or does not hash to the address it came with.
        case keyMismatch
        /// Not a contact code at all.
        case notAContactCode

        public var message: String {
            switch self {
            case .noKey:
                return "This code has no key; ask them to show their ReticaSocial or ReticaMsgr code"
            case .keyMismatch:
                return "This code's key doesn't match its address."
            case .notAContactCode:
                return "That isn't a ReticaSocial or ReticaMsgr ID code."
            }
        }
    }

    /// nil unless `publicKey` is a valid 64-byte Reticulum identity key.
    public init?(publicKey: Data) {
        guard publicKey.count == 64, let key = Identity(publicKey: publicKey) else { return nil }
        identity = IdentityHash(unchecked: key.hash)
        self.publicKey = Data(publicKey)
    }

    public init?(uri: String) {
        guard case let .success(contact) = Self.parse(uri) else { return nil }
        self = contact
    }

    /// The 16-byte lxmf.delivery address (ReticaMsgr's address for this person).
    public var lxmfAddress: Data {
        LXMessage.deliveryHash(identityHash: identity.bytes)
    }

    /// `lxma://<32-hex address>:<128-hex key>`, lowercase. Equal to ReticaMsgr's `ContactURI.encode`.
    public var uri: String {
        Self.lxmaPrefix + hexString(lxmfAddress) + ":" + hexString(publicKey)
    }

    private static let lxmaPrefix = "lxma://"
    private static let addressOnlyPrefixes = ["lxmf://", "lxmf@"]

    /// Accepts `lxma://<address>:<key>` (Retichat also writes `.` for `:`), ignoring case and
    /// surrounding whitespace. The key must be a valid identity key whose lxmf.delivery hash is
    /// the address. Address-only payloads (bare, `lxmf://`, `lxmf@`, `lxma://` with no key) are
    /// recognised so the caller can say why they are refused.
    public static func parse(_ payload: String) -> Result<ContactID, ParseError> {
        var body = payload.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let allowsKey: Bool
        if body.hasPrefix(lxmaPrefix) {
            body.removeFirst(lxmaPrefix.count)
            allowsKey = true
        } else if let prefix = addressOnlyPrefixes.first(where: { body.hasPrefix($0) }) {
            body.removeFirst(prefix.count)
            allowsKey = false
        } else {
            allowsKey = false
        }

        let addressHex: String
        var keyHex: String?
        if let separator = body.firstIndex(where: { $0 == ":" || $0 == "." }) {
            guard allowsKey else { return .failure(.notAContactCode) }
            addressHex = String(body[..<separator])
            keyHex = String(body[body.index(after: separator)...])
        } else {
            addressHex = body
        }
        guard addressHex.count == 32, let address = parseHex(addressHex), address.count == 16 else {
            return .failure(.notAContactCode)
        }
        guard let keyHex else { return .failure(.noKey) }
        guard keyHex.count == 128,
              let key = parseHex(keyHex),
              let contact = ContactID(publicKey: key),
              contact.lxmfAddress == address
        else { return .failure(.keyMismatch) }
        return .success(contact)
    }
}

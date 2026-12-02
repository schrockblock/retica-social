import Foundation
import ComposableArchitecture
import ReTiCA

/// Signs records with the local identity. Wraps a ReTiCA `Identity` (in the app, the shared
/// keychain identity). A value type behind a dependency, so reducers stay pure and tests inject a
/// known identity.
public struct Signer: Sendable, Equatable {
    /// The identity this signer signs as.
    public let identity: IdentityHash
    /// X25519 (32) ‖ Ed25519 (32).
    public let publicKey: Data
    private let key: Identity

    public init(_ identity: Identity) {
        key = identity
        self.identity = IdentityHash(unchecked: identity.hash)
        publicKey = identity.publicKey
    }

    /// The underlying ReTiCA identity, for the live mesh client (signing and transport share one
    /// keypair).
    public var wrappedIdentity: Identity { key }

    /// Ed25519 over arbitrary bytes (nudges, co-signatures).
    public func signRaw(_ data: Data) -> Data { key.sign(data) }

    public func sign<Body>(
        _ body: Body,
        kind: RecordKind,
        scope: Scope,
        issuedAt: UInt64
    ) throws -> SignedRecord<Body> {
        try SignedRecord.sign(body: body, scope: scope, kind: kind, issuedAt: issuedAt, with: key)
    }

    /// A throwaway identity, for tests and previews. Never stored.
    public static func ephemeral() -> Signer { Signer(Identity()) }

    public static func == (lhs: Signer, rhs: Signer) -> Bool {
        lhs.publicKey == rhs.publicKey
    }
}

extension Signer: DependencyKey {
    /// The app installs the keychain identity's signer with `withDependencies` before any reducer
    /// can sign, and builds no store without one. The default is a throwaway identity so the
    /// dependency always resolves; it is never stored.
    public static let liveValue = Signer.ephemeral()
    public static var testValue: Signer { Signer.ephemeral() }
}

extension DependencyValues {
    public var signer: Signer {
        get { self[Signer.self] }
        set { self[Signer.self] = newValue }
    }
}

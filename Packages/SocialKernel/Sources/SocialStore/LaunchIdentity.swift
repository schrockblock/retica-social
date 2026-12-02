import Foundation
import ComposableArchitecture
import ReTiCAKeychain
import SocialKernel

/// The launch-time identity policy. Synchronous: the store is built only once a signer exists.
///
/// Rules (anti-rotation; do not weaken):
/// - mint only when the keychain is empty, the database is empty and no anchor exists;
/// - an empty keychain with local data or an anchor is `.missing` (recoverable: restore the key);
/// - an identity that differs from the anchor is `.replaced` (another app rotated the shared item;
///   ReticaSocial refuses to run as it);
/// - any keychain error is `.failed`. Nothing is ever minted or overwritten on an error.
public enum LaunchIdentity {
    public enum Outcome: Equatable, Sendable {
        case ready(Signer)
        case missing
        case replaced(expected: IdentityHash)
        case failed(String)
    }

    /// Set to "1" in the launch environment by UI tests.
    public static let testHostFlag = "RETICASOCIAL_TEST_HOST"

    /// True when this process runs under tests and must never touch the real keychain.
    public static var isTestHost: Bool { isTestHost(ProcessInfo.processInfo.environment) }

    public static func isTestHost(_ environment: [String: String]) -> Bool {
        environment["XCTestConfigurationFilePath"] != nil || environment[testHostFlag] == "1"
    }

    public static func resolve(ops: KeychainOps, hasLocalData: Bool, anchor: IdentityAnchor) -> Outcome {
        let expected = anchor.load()
        let mayMint = !hasLocalData && expected == nil
        let outcome = SocialIdentityKeychain.load(ops: ops, mayMint: mayMint)
        guard case let .ready(signer) = outcome else { return outcome }
        if let expected {
            guard signer.identity == expected else { return .replaced(expected: expected) }
        } else {
            anchor.save(signer.identity)
        }
        return .ready(signer)
    }

    /// The keychain the app should use: the real one, or, under a test host, an empty in-memory
    /// one that never reaches `SecItem*`.
    public static func keychainOps(isTestHost: Bool) -> KeychainOps {
        isTestHost ? InMemoryKeychain().ops : .live
    }
}

/// The identity hash this device's data belongs to. Public, not secret. Written the first time an
/// identity is ready; it survives exactly the restores that lose the keychain (a backup restores
/// UserDefaults and the database, not the device-only keychain item).
public struct IdentityAnchor: Sendable {
    public var load: @Sendable () -> IdentityHash?
    public var save: @Sendable (IdentityHash) -> Void

    public init(load: @escaping @Sendable () -> IdentityHash?, save: @escaping @Sendable (IdentityHash) -> Void) {
        self.load = load
        self.save = save
    }

    public static func userDefaults(key: String = "reticasocial.expectedIdentityHash") -> IdentityAnchor {
        IdentityAnchor(
            load: { UserDefaults.standard.string(forKey: key).flatMap { IdentityHash(hex: $0) } },
            save: { UserDefaults.standard.set($0.hex, forKey: key) }
        )
    }

    /// Process-local (tests and the test host).
    public static func inMemory(_ initial: IdentityHash? = nil) -> IdentityAnchor {
        let box = LockIsolated<IdentityHash?>(initial)
        return IdentityAnchor(load: { box.value }, save: { box.setValue($0) })
    }
}

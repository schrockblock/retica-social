import Foundation
import ReTiCA
import ReTiCAKeychain
import SocialKernel
import SocialNotify

/// Where ReticaSocial's Reticulum identity lives: the per-device identity shared with the user's
/// other Reticulum apps (ReticaMsgr, Nbhd). Every keychain rule lives in ReTiCA's
/// `IdentityKeychain`; this type only names the location and maps outcomes. There is no legacy
/// location: ReticaSocial never had an identity of its own.
public enum SocialIdentityKeychain {
    public static let shared = IdentityKeychain.Location(
        service: SocialConfig.keychainService,
        accessGroup: SocialConfig.keychainAccessGroup
    )

    /// `mayMint` true: `loadOrCreate` (mints only when nothing exists anywhere). False: `load`,
    /// which never mints and reports an empty keychain as `.missing`. Any keychain error is
    /// `.failed`; nothing is minted or overwritten on an error.
    public static func load(ops: KeychainOps, mayMint: Bool) -> LaunchIdentity.Outcome {
        if mayMint {
            switch IdentityKeychain.loadOrCreate(shared: shared, ops: ops) {
            case let .loaded(identity), let .created(identity), let .migrated(identity):
                return .ready(Signer(identity))
            case let .failed(failure):
                return .failed(describe(failure))
            }
        } else {
            switch IdentityKeychain.load(shared: shared, ops: ops) {
            case let .loaded(identity), let .migrated(identity):
                return .ready(Signer(identity))
            case .absent:
                return .missing
            case let .failed(failure):
                return .failed(describe(failure))
            }
        }
    }

    /// Public facts only (statuses and service names), never key material. Exhaustive with no
    /// `default:` so a new ReTiCA failure fails to compile until someone decides how to show it.
    static func describe(_ failure: IdentityKeychain.Failure) -> String {
        switch failure {
        case let .readFailed(location, status):
            return "The keychain could not be read (\(location.service), status \(status)). If the device is locked, unlock it and reopen the app."
        case let .corrupt(location):
            return "The identity stored under \(location.service) is not a valid Reticulum key. It has been left untouched."
        case let .addFailed(status):
            return "The identity could not be saved to the keychain (status \(status))."
        case let .verifyFailed(status):
            return "The identity saved to the keychain could not be read back (status \(status.map(String.init) ?? "none"))."
        case .mintFailed:
            return "A new identity could not be created."
        case let .invalidLocation(location):
            return "The keychain location \(location.service) has no access group."
        case let .unexpectedItem(service):
            return "An identity item exists under \(service) outside the shared location. Nothing was changed."
        case let .ambiguousItems(location, count):
            return "There are \(count) identity items under \(location.service); the app will not pick one."
        case let .synchronizableItem(location):
            return "The identity under \(location.service) is synced with iCloud; only a device-local identity is used."
        }
    }
}

extension KeychainOps {
    /// Every operation fails with errSecNotAvailable (-25291) without calling `SecItem*`.
    public static let refusing = KeychainOps(
        read: { _ in .failed(-25291) },
        add: { _, _ in .failed(-25291) },
        delete: { _ in .failed(-25291) },
        deleteItem: { _ in .failed(-25291) }
    )
}

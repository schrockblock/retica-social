import Foundation
import ComposableArchitecture
import SocialFeatures
import SocialKernel
import SocialStore

/// The live composition: resolves the shared identity, opens the database and builds the store.
/// A store is built only for a ready identity; every other outcome is a plain explanatory screen.
enum AppRuntime {
    enum Launch {
        case ready(StoreOf<AppFeature>)
        case problem(title: String, message: String)
    }

    /// Under a test host (`LaunchIdentity.isTestHost`) the keychain, anchor and database are all
    /// in memory, so tests never read or write the real shared identity.
    static func build(isTestHost: Bool = LaunchIdentity.isTestHost) -> Launch {
        let opened = Result { try openDatabase(atPath: isTestHost ? "" : databasePath()) }
        guard case let .success(db) = opened else {
            if case let .failure(error) = opened {
                return .problem(
                    title: "Your data could not be opened",
                    message: "ReticaSocial could not open its database: \(error.localizedDescription)")
            }
            fatalError("unreachable")
        }
        let anchor: IdentityAnchor = isTestHost ? .inMemory() : .userDefaults()
        let outcome = LaunchIdentity.resolve(
            ops: LaunchIdentity.keychainOps(isTestHost: isTestHost),
            hasLocalData: databaseHasRecords(db),
            anchor: anchor
        )
        switch outcome {
        case let .ready(signer):
            let recordStore = RecordStore.live(db: db)
            let store = Store(initialState: AppFeature.State(me: signer.identity)) {
                AppFeature()
            } withDependencies: {
                $0.signer = signer
                $0.recordStore = recordStore
            }
            return .ready(store)
        case .missing:
            return .problem(
                title: "Your Reticulum identity is missing",
                message: "This device has ReticaSocial data, but the identity it belongs to is no longer in the keychain. "
                    + "ReticaSocial will not create a new one, because your friends know you by the old one. "
                    + "Restore the identity from a backup in ReticaMsgr, then reopen ReticaSocial.")
        case let .replaced(expected):
            return .problem(
                title: "Your Reticulum identity has changed",
                message: "This device's ReticaSocial data belongs to identity \(expected.hex), but the keychain now holds a "
                    + "different one. ReticaSocial will not run as a different person. Restore the original identity, "
                    + "then reopen ReticaSocial.")
        case let .failed(reason):
            return .problem(title: "Your Reticulum identity is unavailable", message: reason)
        }
    }

    /// `Application Support/ReticaSocial/social.sqlite`, creating the folder if needed.
    static func databasePath() throws -> String {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let directory = base.appendingPathComponent("ReticaSocial", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("social.sqlite").path
    }
}

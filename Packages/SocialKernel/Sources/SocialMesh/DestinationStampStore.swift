import Foundation
import Dependencies

/// The RNS network stamps on our own announces, one per destination of ours (here only
/// `<identity>.reticasocial.sync`), kept across launches. Copied from ReTiCAMsgr.
///
/// RNS 1.6.2 nodes drop an announce without a stamp, and mining one at the default value (25) takes an
/// iPhone 13 mini about 11 s in a Release build (about three times that in Debug). ReTiCA mines it the
/// first time a destination announces, holds that destination's announces until it has the stamp, and
/// reports it with `.destinationStampGenerated`. `MeshRoot` saves it here and hands it back with
/// `.rehydrateDestinationStamp` at every `.start`, so only an identity's first launch waits.
///
/// A stamp is proof of work over public values (destination hash, public key, name hash), not a
/// secret, so it is kept in UserDefaults. ReTiCA checks a rehydrated stamp against the destination
/// before using it and mines a new one when it does not fit, so a stale or damaged entry costs a
/// search and nothing else.
public struct DestinationStampStore: Sendable {
    public var load: @Sendable (_ destinationHash: Data) -> Data?
    public var save: @Sendable (_ destinationHash: Data, _ stamp: Data) -> Void

    public init(load: @escaping @Sendable (Data) -> Data?, save: @escaping @Sendable (Data, Data) -> Void) {
        self.load = load
        self.save = save
    }

    static func key(_ destinationHash: Data) -> String {
        "destinationStamp." + destinationHash.map { String(format: "%02x", $0) }.joined()
    }

    /// Holds nothing: the test and preview value.
    public static let inert = DestinationStampStore(load: { _ in nil }, save: { _, _ in })

    public static func live(_ defaults: UserDefaults) -> DestinationStampStore {
        // UserDefaults is thread-safe; the box only lets the closures capture it as Sendable.
        let box = UncheckedSendableBox(defaults)
        return DestinationStampStore(
            load: { box.value.data(forKey: key($0)) },
            save: { box.value.set($1, forKey: key($0)) })
    }

    /// An in-memory store, for tests that relaunch.
    public static func memory() -> DestinationStampStore {
        let saved = LockIsolated<[Data: Data]>([:])
        return DestinationStampStore(load: { saved.value[$0] },
                                     save: { hash, stamp in saved.withValue { $0[hash] = stamp } })
    }
}

private final class UncheckedSendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

extension DestinationStampStore: DependencyKey {
    public static var liveValue: DestinationStampStore { live(.standard) }
    /// Benign, not `unimplemented`: every `MeshRoot` `.start` reads it.
    public static var testValue: DestinationStampStore { inert }
    public static var previewValue: DestinationStampStore { inert }
}

extension DependencyValues {
    public var destinationStampStore: DestinationStampStore {
        get { self[DestinationStampStore.self] }
        set { self[DestinationStampStore.self] = newValue }
    }
}

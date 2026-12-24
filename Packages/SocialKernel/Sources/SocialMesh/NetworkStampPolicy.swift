import Dependencies

/// Whether the node stamps what it sends: its announces, its path requests and every link request.
///
/// RNS 1.6.2 nodes enforce network stamps and cannot be told not to: they drop an unstamped announce,
/// path request or link request without a word. So the node stamps everything, as 1.6.2 does by
/// default. Announces wait for their stamp, as in reference; it is mined once per destination and kept
/// (`DestinationStampStore`). What we receive is not enforced (`enforceStamps` stays off), so unstamped
/// peers on older versions are still heard. Copied from ReTiCAMsgr.
///
/// Applied at `MeshRoot`'s `.start`, before the endpoint starts. A dependency so that a test which is
/// not about stamping gets none (its test value is off) and needs no stamp generator; the tests about
/// it turn it on.
public struct NetworkStampPolicy: Sendable, Equatable {
    public var stampsWhatWeSend: Bool

    public init(stampsWhatWeSend: Bool) {
        self.stampsWhatWeSend = stampsWhatWeSend
    }

    public static let on = NetworkStampPolicy(stampsWhatWeSend: true)
    public static let off = NetworkStampPolicy(stampsWhatWeSend: false)
}

extension NetworkStampPolicy: DependencyKey {
    public static let liveValue = NetworkStampPolicy.on
    public static let testValue = NetworkStampPolicy.off
    public static let previewValue = NetworkStampPolicy.off
}

extension DependencyValues {
    public var networkStampPolicy: NetworkStampPolicy {
        get { self[NetworkStampPolicy.self] }
        set { self[NetworkStampPolicy.self] = newValue }
    }
}

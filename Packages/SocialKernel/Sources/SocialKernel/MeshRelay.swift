import Foundation

/// One relay (a Reticulum transport node reached over TCP) the device dials. Adapted from Nbhd's
/// `NbhdMesh/MeshRelay.swift`, plus `enabled`. It lives in SocialKernel, not SocialMesh, so the
/// settings feature can use it without linking the live mesh.
///
/// Identity is `host:port` (`id`): two entries for one relay are one relay, whatever `enabled` says.
public struct MeshRelay: Codable, Hashable, Sendable, Identifiable {
    public var host: String
    public var port: UInt16
    /// Disabled relays stay in the list but are not dialled.
    public var enabled: Bool

    public init(host: String, port: UInt16, enabled: Bool = true) {
        self.host = host
        self.port = port
        self.enabled = enabled
    }

    public var id: String { "\(host):\(port)" }

    /// The Gaefu hub, the built-in default.
    public static let gaefu = MeshRelay(host: "gaefu.ddns.net", port: 4242)

    /// The relay list a fresh install starts with.
    public static let defaultList: [MeshRelay] = [.gaefu]

    /// A relay from what a person typed; nil when the host is blank or the port is not 1...65535.
    public static func parse(host: String, port portText: String) -> MeshRelay? {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, !trimmedHost.contains(where: \.isWhitespace),
              let port = UInt16(portText.trimmingCharacters(in: .whitespacesAndNewlines)), port > 0
        else { return nil }
        return MeshRelay(host: trimmedHost, port: port)
    }
}

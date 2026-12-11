import Foundation
import ComposableArchitecture

/// One picked photo made ready to post: the entry the post carries, and the bytes of each tier it
/// names, keyed by blob id.
public struct EncodedPhoto: Equatable, Sendable {
    public var item: MediaItem
    public var blobs: [BlobID: Data]

    public init(item: MediaItem, blobs: [BlobID: Data]) {
        self.item = item
        self.blobs = blobs
    }
}

/// Turns a picked image file into its tiers and placeholder, on this phone, before the post is
/// signed. Every tier is a JPEG with the orientation applied to the pixels and no metadata.
@DependencyClient
public struct PhotoEncoder: Sendable {
    /// nil when `source` does not decode as an image.
    public var encode: @Sendable (_ source: Data, _ limits: MediaLimits) async -> EncodedPhoto? = { _, _ in nil }
}

extension PhotoEncoder: TestDependencyKey {
    /// Unimplemented. The live value is `PhotoEncoder.live` in SocialStore (ImageIO), which
    /// conforms this type to `DependencyKey` there.
    public static let testValue = PhotoEncoder()
}

extension DependencyValues {
    public var photoEncoder: PhotoEncoder {
        get { self[PhotoEncoder.self] }
        set { self[PhotoEncoder.self] = newValue }
    }
}

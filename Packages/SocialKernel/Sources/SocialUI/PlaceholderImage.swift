import SwiftUI
import ImageIO
import CoreGraphics
import ComposableArchitecture
import SocialKernel
import SocialFeatures

/// A decoded picture that may cross from the decoding task to the screen. (`CGImage` is immutable.)
struct DecodedImage: @unchecked Sendable {
    let cgImage: CGImage

    var image: Image { Image(decorative: cgImage, scale: 1) }
}

/// Turns bytes into pictures for the photo screens. Platform-neutral (ImageIO and CoreGraphics
/// only), as `QRCodeImage` is, so the same code runs on iOS and macOS.
enum PhotoImages {
    /// Decoded placeholders by their hash bytes: a placeholder is decoded once, however often its
    /// tile is redrawn.
    private final class PlaceholderCache: @unchecked Sendable {
        let cache = NSCache<NSData, CGImage>()
        init() { cache.countLimit = 500 }
    }

    private static let placeholders = PlaceholderCache()

    /// The blurred picture a ThumbHash stands for; nil when the bytes are not a ThumbHash.
    static func placeholder(_ hash: Data) -> CGImage? {
        let key = hash as NSData
        if let cached = placeholders.cache.object(forKey: key) { return cached }
        guard let decoded = ThumbHash.decode(hash), decoded.width > 0, decoded.height > 0,
              decoded.rgba.count >= decoded.width * decoded.height * 4,
              let provider = CGDataProvider(data: Data(decoded.rgba) as CFData),
              let image = CGImage(
                  width: decoded.width, height: decoded.height, bitsPerComponent: 8, bitsPerPixel: 32,
                  bytesPerRow: decoded.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        placeholders.cache.setObject(image, forKey: key)
        return image
    }

    /// Decodes image bytes no larger than `maxPixel` on the longest side (a tile never holds more
    /// pixels than it draws). nil when the bytes are not an image.
    static func decode(_ data: Data, maxPixel: Int) -> DecodedImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as [CFString: Any] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else { return nil }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixel),
        ] as [CFString: Any] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        return DecodedImage(cgImage: image)
    }

    /// `decode`, off the main actor.
    static func decodeInBackground(_ data: Data, maxPixel: Int) async -> DecodedImage? {
        await Task.detached(priority: .userInitiated) {
            decode(data, maxPixel: maxPixel)
        }.value
    }

    /// Reads a held blob and decodes it for a tile `maxPixel` across, off the main actor, and
    /// records that it was shown. nil when the blob is not held or is not an image.
    static func load(_ blob: BlobID, maxPixel: Int, reader: PhotoReader) async -> DecodedImage? {
        await Task.detached(priority: .userInitiated) {
            guard let data = await reader.data(blob), let image = decode(data, maxPixel: maxPixel) else {
                return nil as DecodedImage?
            }
            await reader.shown(blob, at: UInt64(max(0, Date().timeIntervalSince1970 * 1000)))
            return image
        }.value
    }
}

/// A photo's blurred placeholder, stretched over whatever frame it is given. A grey block when the
/// post's placeholder bytes do not decode.
struct PlaceholderImage: View {
    let hash: Data

    var body: some View {
        if let image = PhotoImages.placeholder(hash) {
            Image(decorative: image, scale: 1)
                .resizable()
                .interpolation(.high)
        } else {
            Color.gray.opacity(0.25)
        }
    }
}

// MARK: - What every photo tile reads

/// Which blobs are held, being fetched (with progress from 0 to 1) or failed: `MediaFeature`'s
/// state as the screens need it.
struct PhotoMedia: Equatable {
    var held: Set<BlobID> = []
    var fetching: [BlobID: Double] = [:]
    var failed: Set<BlobID> = []
}

/// What a photo screen can ask of the app root without a store of its own.
struct PhotoActions {
    /// Fetch these failed blobs again.
    var retry: @MainActor ([BlobID]) -> Void = { _ in }
    /// Open the viewer on a post at one of its photos (for screens whose feature has no photo action).
    var open: @MainActor (RecordID, Int) -> Void = { _, _ in }
    /// The photo posts on screen on the group page.
    var groupPostsVisible: @MainActor ([RecordID]) -> Void = { _ in }
}

private struct PhotoMediaKey: EnvironmentKey {
    static var defaultValue: PhotoMedia { PhotoMedia() }
}

private struct PhotoActionsKey: EnvironmentKey {
    static var defaultValue: PhotoActions { PhotoActions() }
}

extension EnvironmentValues {
    var photoMedia: PhotoMedia {
        get { self[PhotoMediaKey.self] }
        set { self[PhotoMediaKey.self] = newValue }
    }

    var photoActions: PhotoActions {
        get { self[PhotoActionsKey.self] }
        set { self[PhotoActionsKey.self] = newValue }
    }
}

/// Puts the app's photo state and actions in the environment of everything below. Its own body is
/// what observes `media`, so a fetch's progress redraws the photo tiles and not the whole app.
struct PhotoEnvironment: ViewModifier {
    let store: StoreOf<AppFeature>

    func body(content: Content) -> some View {
        content
            .environment(\.photoMedia, PhotoMedia(held: store.media.held, fetching: store.media.fetching,
                                                  failed: store.media.failed))
            .environment(\.photoActions, PhotoActions(
                retry: { [store] blobs in
                    for blob in blobs { store.send(.media(.retryTapped(blob))) }
                },
                open: { [store] post, index in store.send(.photoTapped(post, index: index)) },
                groupPostsVisible: { [store] posts in store.send(.groupPostsVisible(posts)) }))
    }
}

/// Collects which photo posts are on screen and reports the set once it has been still for
/// 150 ms, so a fling through the feed asks for nothing it passed.
struct PhotoVisibility: ViewModifier {
    let visible: Set<RecordID>
    let report: @MainActor ([RecordID]) -> Void

    func body(content: Content) -> some View {
        content.task(id: visible) {
            guard !visible.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            report(Array(visible))
        }
    }
}

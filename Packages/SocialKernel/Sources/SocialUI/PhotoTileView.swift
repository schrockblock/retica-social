import SwiftUI
import ComposableArchitecture
import SocialKernel
import SocialFeatures

/// One photo, filling the frame it is given: the blurred placeholder at once, then the best tier
/// held for this use over it (`PhotoTiers.choose`), swapped in as larger ones arrive. When a tier
/// it wants has failed and nothing better is held, a small retry mark; tapping it asks again.
///
/// The bytes are read and decoded off the main actor, no larger than the tile draws.
struct PhotoTileView: View {
    let item: MediaItem
    var use: PhotoTiers.Use = .tile
    /// `.fill` crops to the frame (cards); `.fit` shows the whole photo (the viewer).
    var contentMode: ContentMode = .fill

    @Environment(\.photoMedia) private var media
    @Environment(\.photoActions) private var actions
    @Environment(\.displayScale) private var displayScale
    @Dependency(\.photoReader) private var reader
    @State private var loaded: Loaded?
    @State private var size: CGSize = .zero

    private struct Loaded {
        var blob: BlobID
        var image: DecodedImage
    }

    /// What decides a reload: the blob to show and how many pixels the tile draws.
    private struct Request: Equatable {
        var blob: BlobID?
        var maxPixel: Int
        var isMeasured: Bool
    }

    private var choice: PhotoTiers.Choice {
        PhotoTiers.choose(item, for: use, held: media.held, failed: media.failed)
    }

    /// The longest side of the tile in pixels, in steps of 64 so a small layout change does not
    /// decode the photo again. For `.fill` the photo's longer side may exceed the tile's, so the
    /// photo's shape is taken into account.
    private var maxPixel: Int {
        let width = max(size.width, 1) * displayScale
        let height = max(size.height, 1) * displayScale
        var longest = max(width, height)
        if contentMode == .fill, item.w > 0, item.h > 0 {
            let shape = CGFloat(item.w) / CGFloat(item.h)
            longest = max(longest, max(height * shape, width / shape))
        }
        return min(Int((longest / 64).rounded(.up)) * 64, 4_096)
    }

    var body: some View {
        let choice = choice
        Color.clear
            .overlay {
                if contentMode == .fill {
                    PlaceholderImage(hash: item.ph)
                } else {
                    PlaceholderImage(hash: item.ph)
                        .aspectRatio(Self.shape(of: item), contentMode: .fit)
                }
            }
            .overlay {
                if let loaded {
                    loaded.image.image
                        .resizable()
                        .aspectRatio(contentMode: contentMode)
                        .transition(.opacity)
                }
            }
            .clipped()
            .overlay(alignment: .bottomTrailing) {
                if !choice.retry.isEmpty {
                    retryMark(choice.retry)
                }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .task(id: Request(blob: choice.show?.hash, maxPixel: maxPixel,
                              isMeasured: size.width > 0 && size.height > 0)) {
                await load(choice.show?.hash)
            }
    }

    /// The photo's width over height; square when the post gives no usable size.
    static func shape(of item: MediaItem) -> CGFloat {
        item.w > 0 && item.h > 0 ? CGFloat(item.w) / CGFloat(item.h) : 1
    }

    private func load(_ blob: BlobID?) async {
        guard let blob else {
            loaded = nil
            return
        }
        // Not measured yet: the next pass, with a size, loads.
        guard size.width > 0, size.height > 0 else { return }
        guard let image = await PhotoImages.load(blob, maxPixel: maxPixel, reader: reader) else { return }
        guard !Task.isCancelled else { return }
        withAnimation(.easeOut(duration: 0.15)) {
            loaded = Loaded(blob: blob, image: image)
        }
    }

    private func retryMark(_ blobs: [BlobID]) -> some View {
        Button {
            actions.retry(blobs)
        } label: {
            Image(systemName: "arrow.clockwise")
                .font(.footnote.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(.black.opacity(0.55), in: Circle())
                // A finger-sized target around the small mark.
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Try loading this photo again")
        .accessibilityIdentifier("photo.retry")
    }
}

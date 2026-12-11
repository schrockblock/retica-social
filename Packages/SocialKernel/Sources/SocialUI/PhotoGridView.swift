import SwiftUI
import SocialKernel

/// A post's photos in a card: one at its own shape, two side by side, three as one tall and two
/// stacked, four or more as a 2 x 2 grid with "+N" over the fourth (`PhotoLayout`). Each tile is
/// tappable over its whole area.
struct PhotoGridView: View {
    let items: [MediaItem]
    /// The index of the tapped photo among `items`; nil makes the tiles plain pictures.
    let onTap: ((Int) -> Void)?

    var body: some View {
        let shown = Array(items.prefix(PhotoLayout.maxShown))
        let hidden = PhotoLayout.overflow(count: items.count)
        PhotoGridLayout(count: items.count, aspect: items.first.map(PhotoTileView.shape(of:)) ?? 1) {
            ForEach(Array(shown.enumerated()), id: \.offset) { index, item in
                tile(item, index: index, overflow: index == shown.count - 1 ? hidden : 0)
            }
        }
        .clipShape(.rect(cornerRadius: FeedStyle.cardCorner))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("post.photos")
    }

    @ViewBuilder
    private func tile(_ item: MediaItem, index: Int, overflow: Int) -> some View {
        let picture = PhotoTileView(item: item)
            .overlay {
                if overflow > 0 {
                    ZStack {
                        Color.black.opacity(0.45)
                        Text("+\(overflow)")
                            .font(.title.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                    .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .accessibilityLabel(overflow > 0
                                ? "Photo \(index + 1) of \(items.count), and \(overflow) more"
                                : "Photo \(index + 1) of \(items.count)")
            .accessibilityIdentifier("post.photo")
        if let onTap {
            picture
                .onTapGesture { onTap(index) }
                .accessibilityAddTraits(.isButton)
        } else {
            picture
        }
    }
}

/// Places the tiles where `PhotoLayout.frames` says, for whatever width the card offers.
private struct PhotoGridLayout: Layout {
    let count: Int
    let aspect: CGFloat

    private func frames(width: CGFloat?) -> [CGRect] {
        PhotoLayout.frames(count: count, aspect: aspect, width: width ?? 320)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 320
        return CGSize(width: width, height: PhotoLayout.height(of: frames(width: width)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, frames(width: bounds.width)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading,
                          proposal: ProposedViewSize(width: frame.width, height: frame.height))
        }
    }
}

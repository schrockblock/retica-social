import SwiftUI
import PhotosUI
import ComposableArchitecture
import SocialKernel
import SocialFeatures

/// One chosen photo in the composer's strip: its smallest tier, decoded from the draft itself
/// (nothing is in the blob store until the post is published).
private struct DraftThumbnail: View {
    let draft: ComposerFeature.Draft
    @State private var image: DecodedImage?
    @Environment(\.displayScale) private var displayScale

    static let side: CGFloat = 72

    var body: some View {
        Color.clear
            .overlay { PlaceholderImage(hash: draft.encoded.item.ph) }
            .overlay {
                if let image {
                    image.image
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                }
            }
            .frame(width: Self.side, height: Self.side)
            .clipShape(.rect(cornerRadius: FeedStyle.cardCorner))
            .task(id: draft.id) {
                // The smallest tier is plenty for a 72-point square.
                guard let tier = draft.encoded.item.tiers.min(by: { $0.size < $1.size }),
                      let bytes = draft.encoded.blobs[tier.hash]
                else { return }
                image = await PhotoImages.decodeInBackground(bytes, maxPixel: Int(Self.side * displayScale * 2))
            }
    }
}

/// The box at the top of the feed: "What's on your mind, <name>?", the chosen photos, the audience
/// menu, "Add photos", "Event" (its form opens in the box), Post, and the live note saying whether the post will arrive at once.
public struct ComposerView: View {
    @Bindable var store: StoreOf<ComposerFeature>
    let prompt: String
    let myName: String
    @State private var isFocused = false
    /// What the photo picker last returned; emptied as soon as the files are being loaded.
    @State private var picked: [PhotosPickerItem] = []
    @State private var isLoadingPicks = false
    @Dependency(\.mediaLimits) private var mediaLimits

    public init(store: StoreOf<ComposerFeature>, prompt: String, myName: String) {
        self.store = store
        self.prompt = prompt
        self.myName = myName
    }

    public static let fitsNote = "Short posts arrive instantly, even when friends' phones are asleep"
    public static let tooLongNote = "Longer posts arrive when friends next open the app"

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                InitialsAvatar(name: myName, person: store.me)
                GrowingTextField(placeholder: prompt, text: $store.text, isFocused: $isFocused, maxLines: 8)
                    .accessibilityIdentifier("composer.text")
                    .padding(.top, 8)
            }
            if let event = store.event {
                // Not `Binding($store.event)`: that force-unwraps, and the fields still read it for a
                // moment after posting clears the draft, which crashed the app.
                ComposerEventForm(draft: Binding(
                    get: { store.event ?? event },
                    set: { draft in if store.event != nil { $store.event.wrappedValue = draft } }),
                                  disabled: store.isPosting) {
                    store.send(.removeEventTapped)
                }
            }
            if !store.photoOrder.isEmpty {
                photoStrip
            }
            if let photoError = store.photoError {
                Text(photoError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("composer.photoError")
            }
            // One row when it fits; on a phone, with "Event" too, the audience and Post go on a
            // second row rather than squeezing every label onto two lines.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    audienceControl
                    attachButtons
                    Spacer(minLength: 0)
                    postButton
                }
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        attachButtons
                        Spacer(minLength: 0)
                    }
                    HStack(spacing: 12) {
                        audienceControl
                        Spacer(minLength: 0)
                        postButton
                    }
                }
            }
            .onChange(of: picked) { _, items in loadPicks(items) }
            Group {
                if let error = store.error {
                    Text(error).foregroundStyle(.red)
                } else {
                    Text(store.fitsOnePacket ? Self.fitsNote : Self.tooLongNote)
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("composer.note")
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: .rect(cornerRadius: FeedStyle.cardCorner))
        .overlay(RoundedRectangle(cornerRadius: FeedStyle.cardCorner).stroke(Color.gray.opacity(0.25)))
    }

    @ViewBuilder
    private var audienceControl: some View {
        if store.fixedAudience == nil {
            audienceMenu
                .fixedSize()
        } else {
            AudienceBadgeView(label: store.audienceLabel)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize()
        }
    }

    @ViewBuilder
    private var attachButtons: some View {
        addPhotosButton
            .fixedSize()
        if store.event == nil {
            eventButton
                .fixedSize()
        }
    }

    private var postButton: some View {
        Button {
            store.send(.postTapped)
        } label: {
            HStack(spacing: 6) {
                if store.isPosting {
                    ProgressView().controlSize(.small)
                }
                Text("Post")
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
        .buttonStyle(.borderedProminent)
        .tint(FeedStyle.accent)
        .disabled(!store.canPost)
        .accessibilityIdentifier("composer.post")
        .fixedSize()
    }

    /// How many more photos this post can take.
    private var photoRoom: Int {
        max(0, mediaLimits.maxPhotos - store.photoOrder.count)
    }

    /// "Add photos": the system photo picker, images only, for as many as the post can still
    /// take. The picker runs out of process, so the app asks for no photo-library permission.
    private var addPhotosButton: some View {
        PhotosPicker(selection: $picked, maxSelectionCount: max(1, photoRoom), selectionBehavior: .ordered,
                     matching: .images) {
            Label("Add photos", systemImage: "photo.on.rectangle")
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.gray.opacity(0.15), in: .rect(cornerRadius: 4))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(photoRoom == 0 || store.isPosting || isLoadingPicks)
        .accessibilityIdentifier("composer.addPhotos")
    }

    /// The picker's picks, loaded once. Attached once, outside the `ViewThatFits` (which builds the
    /// button in both of its layouts), so a pick is never loaded twice.
    private func loadPicks(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        picked = []
        isLoadingPicks = true
        Task {
            // In pick order. A pick whose file cannot be loaded goes in as empty bytes, so the
            // composer drops it with its "couldn't be read" message like any unreadable file.
            var files: [Data] = []
            for item in items {
                files.append((try? await item.loadTransferable(type: Data.self)) ?? Data())
            }
            isLoadingPicks = false
            store.send(.photosPicked(files))
        }
    }

    /// "Event": makes this post an event; its form opens in the box, starting at the next whole hour.
    private var eventButton: some View {
        Button {
            store.send(.eventTapped)
        } label: {
            Label("Event", systemImage: "calendar")
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.gray.opacity(0.15), in: .rect(cornerRadius: 4))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(store.isPosting)
        .accessibilityIdentifier("composer.event.add")
    }

    /// The chosen photos in pick order, each with a remove button, then a spinner for each pick
    /// still being prepared.
    private var photoStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(store.photos) { draft in
                    DraftThumbnail(draft: draft)
                        .overlay(alignment: .topTrailing) {
                            Button {
                                store.send(.removePhotoTapped(draft.id))
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.title3)
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, .black.opacity(0.6))
                                    // A finger-sized target around the small mark.
                                    .frame(width: 36, height: 36, alignment: .topTrailing)
                                    .padding(2)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(store.isPosting)
                            .accessibilityLabel("Remove photo")
                            .accessibilityIdentifier("composer.photo.remove")
                        }
                        .accessibilityIdentifier("composer.photo")
                }
                ForEach(0..<store.encodingCount, id: \.self) { _ in
                    ProgressView()
                        .frame(width: DraftThumbnail.side, height: DraftThumbnail.side)
                        .background(Color.gray.opacity(0.15), in: .rect(cornerRadius: FeedStyle.cardCorner))
                        .accessibilityLabel("Preparing photo")
                }
            }
        }
        .accessibilityIdentifier("composer.photos")
    }

    private var audienceMenu: some View {
        Menu {
            ForEach(store.choices) { choice in
                Button {
                    store.send(.audienceSelected(choice.scope))
                } label: {
                    if choice.scope == store.audience {
                        Label(choice.label, systemImage: "checkmark")
                    } else {
                        Text(choice.label)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                AudienceBadgeView(label: store.audienceLabel)
                Image(systemName: "chevron.down")
                    .imageScale(.small)
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.gray.opacity(0.15), in: .rect(cornerRadius: 4))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("composer.audience")
    }
}

// MARK: - Growing text field

/// A multi-line field that grows with its text up to `maxLines`, then scrolls. Copied from
/// ReTiCAMsgr's `ComposerTextField`: on iOS a `UITextView` kept in step with `text`, because
/// SwiftUI's multi-line `TextField` can ignore a change made to its binding from code, which left
/// the sent text in the field after the draft was cleared on Send.
struct GrowingTextField: View {
    let placeholder: String
    @Binding var text: String
    @Binding var isFocused: Bool
    var maxLines = 5

    var body: some View {
        #if os(iOS)
        GrowingTextView(text: $text, isFocused: $isFocused, maxLines: maxLines, label: placeholder)
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(placeholder)
                        .foregroundStyle(.placeholder)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        #else
        SystemGrowingTextField(placeholder: placeholder, text: $text, isFocused: $isFocused, maxLines: maxLines)
        #endif
    }
}

#if os(iOS)
import UIKit

private struct GrowingTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    let maxLines: Int
    let label: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    fileprivate static func style(_ view: UITextView) {
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textColor = .label
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
    }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        Self.style(view)
        view.delegate = context.coordinator
        view.isScrollEnabled = false
        view.accessibilityLabel = label
        view.text = text
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.parent = self
        if view.text != text { view.text = text }
        if context.coordinator.requestedFocus != isFocused {
            context.coordinator.requestedFocus = isFocused
            let wanted = isFocused
            DispatchQueue.main.async {
                if wanted, !view.isFirstResponder {
                    view.becomeFirstResponder()
                } else if !wanted, view.isFirstResponder {
                    view.resignFirstResponder()
                }
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let natural = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let limit = context.coordinator.heightLimit(lines: maxLines, like: uiView)
        let scrolls = natural > limit
        if uiView.isScrollEnabled != scrolls { uiView.isScrollEnabled = scrolls }
        return CGSize(width: width, height: min(natural, limit))
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: GrowingTextView
        var requestedFocus = false
        private var limit: (lines: Int, pointSize: CGFloat, height: CGFloat)?

        init(_ parent: GrowingTextView) { self.parent = parent }

        func heightLimit(lines: Int, like view: UITextView) -> CGFloat {
            let pointSize = view.font?.pointSize ?? 0
            if let limit, limit.lines == lines, limit.pointSize == pointSize { return limit.height }
            let sizer = UITextView()
            GrowingTextView.style(sizer)
            sizer.font = view.font
            sizer.isScrollEnabled = false
            sizer.text = Array(repeating: "M", count: max(lines, 1)).joined(separator: "\n")
            let height = sizer.sizeThatFits(CGSize(width: 1000, height: CGFloat.greatestFiniteMagnitude)).height
            limit = (lines, pointSize, height)
            return height
        }

        func textViewDidChange(_ textView: UITextView) {
            let text = textView.text ?? ""
            if parent.text != text { parent.text = text }
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            requestedFocus = true
            if !parent.isFocused { parent.isFocused = true }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            requestedFocus = false
            if parent.isFocused { parent.isFocused = false }
        }
    }
}
#else
private struct SystemGrowingTextField: View {
    let placeholder: String
    @Binding var text: String
    @Binding var isFocused: Bool
    let maxLines: Int
    @FocusState private var focused: Bool

    var body: some View {
        TextField(placeholder, text: $text, axis: .vertical)
            .lineLimit(1...maxLines)
            .textFieldStyle(.plain)
            .focused($focused)
            .onChange(of: isFocused) { _, new in if focused != new { focused = new } }
            .onChange(of: focused) { _, new in if isFocused != new { isFocused = new } }
    }
}
#endif

import SwiftUI
import ComposableArchitecture
import SocialKernel
import SocialFeatures
#if os(iOS)
import Photos
#elseif os(macOS)
import AppKit
import UniformTypeIdentifiers
#endif

/// The full-screen photo viewer: one post's photos on black, swiped between (arrows on a Mac),
/// each pinched or double-tapped to zoom, with a progress ring while the full size arrives, a
/// close button, "2 of 5" and Save.
///
/// Opening it and settling on another photo are reported to the app root (`viewerPaged`), which
/// asks for that photo's full size.
struct PhotoViewerView: View {
    let viewer: AppFeature.PhotoViewer
    let onPage: (Int) -> Void
    let onClose: () -> Void

    @Environment(\.photoMedia) private var media
    @Dependency(\.photoReader) private var reader
    @State private var saveNote: String?
    @State private var isSaving = false

    static let savedNote = "Saved"
    static let saveFailedNote = "Couldn't save the photo"
    static let saveDeniedNote = "Allow adding photos in Settings to save"

    private var page: Binding<Int> {
        Binding(get: { viewer.index }, set: { onPage($0) })
    }

    private var current: MediaItem? {
        viewer.items.indices.contains(viewer.index) ? viewer.items[viewer.index] : nil
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            pager
            VStack(spacing: 0) {
                topBar
                Spacer()
                if let saveNote {
                    Text(saveNote)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.black.opacity(0.6), in: Capsule())
                        .padding(.bottom, 24)
                        .transition(.opacity)
                        .accessibilityIdentifier("viewer.saveNote")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 640, minHeight: 480)
        #endif
        .preferredColorScheme(.dark)
        .accessibilityIdentifier("viewer")
    }

    // MARK: - Pages

    @ViewBuilder
    private var pager: some View {
        #if os(iOS)
        TabView(selection: page) {
            ForEach(Array(viewer.items.enumerated()), id: \.offset) { index, item in
                ZoomablePhoto(item: item)
                    .tag(index)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .ignoresSafeArea()
        #else
        if let current {
            ZoomablePhoto(item: current)
                .id(viewer.index)
                .overlay {
                    HStack {
                        pageButton("chevron.left", to: viewer.index - 1)
                            .keyboardShortcut(.leftArrow, modifiers: [])
                        Spacer()
                        pageButton("chevron.right", to: viewer.index + 1)
                            .keyboardShortcut(.rightArrow, modifiers: [])
                    }
                    .padding(.horizontal, 12)
                }
        }
        #endif
    }

    #if !os(iOS)
    @ViewBuilder
    private func pageButton(_ symbol: String, to index: Int) -> some View {
        Button {
            onPage(index)
        } label: {
            barIcon(symbol)
        }
        .buttonStyle(.plain)
        .opacity(viewer.items.indices.contains(index) ? 1 : 0)
        .disabled(!viewer.items.indices.contains(index))
        .accessibilityLabel(index < viewer.index ? "Previous photo" : "Next photo")
    }
    #endif

    // MARK: - Bar

    private var topBar: some View {
        HStack {
            Button(action: onClose) {
                barIcon("xmark")
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Close")
            .accessibilityIdentifier("viewer.close")
            Spacer()
            if viewer.items.count > 1 {
                Text("\(viewer.index + 1) of \(viewer.items.count)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .accessibilityIdentifier("viewer.count")
            }
            Spacer()
            Button {
                save()
            } label: {
                barIcon("square.and.arrow.down")
            }
            .buttonStyle(.plain)
            .disabled(isSaving || savable == nil)
            .opacity(savable == nil ? 0.4 : 1)
            .accessibilityLabel("Save to Photos")
            .accessibilityIdentifier("viewer.save")
        }
        .padding(.horizontal, 8)
        .padding(.top, 4)
    }

    /// A bar button's picture: a round mark inside a finger-sized, wholly tappable square.
    private func barIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.body.weight(.semibold))
            .foregroundStyle(.white)
            .frame(width: 34, height: 34)
            .background(.black.opacity(0.5), in: Circle())
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    // MARK: - Save

    /// The largest tier of the photo showing that is held: what Save writes out.
    private var savable: MediaTier? {
        guard let current else { return nil }
        return PhotoTiers.choose(current, for: .viewer, held: media.held, failed: media.failed).show
    }

    private func save() {
        guard let tier = savable, !isSaving else { return }
        isSaving = true
        Task {
            let note: String?
            if let data = await reader.data(tier.hash) {
                note = await PhotoSaver.save(data)
            } else {
                note = Self.saveFailedNote
            }
            isSaving = false
            guard let note else { return }   // cancelled (the Mac's save panel)
            withAnimation { saveNote = note }
            try? await Task.sleep(for: .seconds(2))
            withAnimation { if saveNote == note { saveNote = nil } }
        }
    }
}

/// Writes a photo out: to the photo library on iOS (add-only access, asked for at the first save),
/// to a file the person chooses on a Mac.
enum PhotoSaver {
    /// The note to show, or nil when the person cancelled.
    @MainActor
    static func save(_ data: Data) async -> String? {
        #if os(iOS)
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return PhotoViewerView.saveDeniedNote }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                // The JPEG as it was fetched: no re-encode.
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
            }
            return PhotoViewerView.savedNote
        } catch {
            return PhotoViewerView.saveFailedNote
        }
        #elseif os(macOS)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.jpeg]
        panel.nameFieldStringValue = "Photo.jpg"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            try data.write(to: url, options: .atomic)
            return PhotoViewerView.savedNote
        } catch {
            return PhotoViewerView.saveFailedNote
        }
        #else
        return PhotoViewerView.saveFailedNote
        #endif
    }
}

/// One photo of the viewer, fitted to the screen: pinch to zoom (up to 5x), drag to move while
/// zoomed, double-tap to zoom in to 2.5x and back. A ring shows the full size arriving.
private struct ZoomablePhoto: View {
    let item: MediaItem

    @Environment(\.photoMedia) private var media
    @State private var scale: CGFloat = 1
    @State private var settledScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var settledOffset: CGSize = .zero

    private static let most: CGFloat = 5
    private static let doubleTap: CGFloat = 2.5

    /// Progress of the tier the viewer is waiting for, when it is being fetched.
    private var progress: Double? {
        let choice = PhotoTiers.choose(item, for: .viewer, held: media.held, failed: media.failed)
        return choice.pending.flatMap { media.fetching[$0] }
    }

    var body: some View {
        PhotoTileView(item: item, use: .viewer, contentMode: .fit)
            .scaleEffect(scale)
            .offset(offset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(magnify)
            // Dragging the photo only when zoomed, so a swipe still turns the page at 1x.
            .gesture(scale > 1 ? drag : nil)
            .onTapGesture(count: 2) {
                withAnimation(.easeInOut(duration: 0.2)) {
                    if scale > 1 {
                        reset()
                    } else {
                        scale = Self.doubleTap
                        settledScale = Self.doubleTap
                    }
                }
            }
            .overlay {
                if let progress {
                    ProgressRing(progress: progress)
                        .allowsHitTesting(false)
                }
            }
            .onDisappear { reset() }
    }

    private var magnify: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                scale = min(max(settledScale * value.magnification, 1), Self.most)
            }
            .onEnded { _ in
                settledScale = scale
                if scale <= 1 {
                    withAnimation(.easeInOut(duration: 0.2)) { reset() }
                }
            }
    }

    private var drag: some Gesture {
        DragGesture()
            .onChanged { value in
                offset = CGSize(width: settledOffset.width + value.translation.width,
                                height: settledOffset.height + value.translation.height)
            }
            .onEnded { _ in settledOffset = offset }
    }

    private func reset() {
        scale = 1
        settledScale = 1
        offset = .zero
        settledOffset = .zero
    }
}

/// A thin ring that fills clockwise from the top as `progress` goes from 0 to 1.
private struct ProgressRing: View {
    let progress: Double

    var body: some View {
        ZStack {
            Circle()
                .stroke(.white.opacity(0.25), lineWidth: 4)
            Circle()
                .trim(from: 0, to: min(max(progress, 0.02), 1))
                .stroke(.white, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.2), value: progress)
        }
        .frame(width: 44, height: 44)
        .padding(10)
        .background(.black.opacity(0.35), in: Circle())
        .accessibilityElement()
        .accessibilityLabel("Loading full size")
        .accessibilityValue("\(Int((min(max(progress, 0), 1) * 100).rounded())) percent")
        .accessibilityIdentifier("viewer.progress")
    }
}

/// Presents the viewer over whatever this is attached to, while `isActive` and a photo is open.
/// A cover cannot rise from a view that is itself covered by a sheet, so the app root attaches
/// this to its tabs (active while no sheet is up) and to the profile sheet (always active).
struct PhotoViewerPresenter: ViewModifier {
    let store: StoreOf<AppFeature>
    let isActive: Bool

    private var isPresented: Binding<Bool> {
        Binding(
            get: { isActive && store.viewer != nil },
            set: { shown in
                if !shown, store.viewer != nil { store.send(.viewerClosed) }
            })
    }

    func body(content: Content) -> some View {
        #if os(iOS)
        content.fullScreenCover(isPresented: isPresented) { cover }
        #else
        content.sheet(isPresented: isPresented) { cover }
        #endif
    }

    @ViewBuilder
    private var cover: some View {
        if let viewer = store.viewer {
            PhotoViewerView(viewer: viewer,
                            onPage: { store.send(.viewerPaged($0)) },
                            onClose: { store.send(.viewerClosed) })
                .modifier(PhotoEnvironment(store: store))
        }
    }
}

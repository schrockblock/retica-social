import SwiftUI
import ComposableArchitecture
import SocialKernel
import SocialFeatures

/// The box at the top of the feed: "What's on your mind, <name>?", the audience menu, Post, and the
/// live note saying whether the post will arrive at once.
public struct ComposerView: View {
    @Bindable var store: StoreOf<ComposerFeature>
    let prompt: String
    let myName: String
    @State private var isFocused = false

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
            HStack(spacing: 12) {
                if store.fixedAudience == nil {
                    audienceMenu
                } else {
                    AudienceBadgeView(label: store.audienceLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    store.send(.postTapped)
                } label: {
                    Text("Post")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(FeedStyle.accent)
                .disabled(!store.canPost)
                .accessibilityIdentifier("composer.post")
            }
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

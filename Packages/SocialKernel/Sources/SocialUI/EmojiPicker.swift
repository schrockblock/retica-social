import SwiftUI
import SocialKernel

/// An invisible field that brings up the system's emoji chooser and reports the first emoji picked.
///
/// Set `isActive` to true to open it: on iOS a zero-size text field becomes first responder with the
/// emoji keyboard; on macOS a zero-size field takes focus and the Character Viewer opens. The first
/// typed `Character` that `ReactionBody.isValidEmoji` accepts goes to `onPick`; the field then
/// clears itself, gives up focus and sets `isActive` back to false. Anything else typed is dropped.
struct EmojiPicker: View {
    @Binding var isActive: Bool
    let onPick: (String) -> Void

    var body: some View {
        EmojiField(isActive: $isActive, onPick: onPick)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
    }

    /// The first character of `text` that is a reaction emoji, or nil.
    static func firstEmoji(in text: String) -> String? {
        text.lazy.map(String.init).first(where: ReactionBody.isValidEmoji)
    }
}

#if os(iOS)
import UIKit

/// A text field that asks for the emoji keyboard.
final class EmojiTextField: UITextField {
    override var textInputMode: UITextInputMode? {
        UITextInputMode.activeInputModes.first { $0.primaryLanguage == "emoji" } ?? super.textInputMode
    }
}

private struct EmojiField: UIViewRepresentable {
    @Binding var isActive: Bool
    let onPick: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> EmojiTextField {
        let field = EmojiTextField(frame: .zero)
        field.tintColor = .clear
        field.textColor = .clear
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.isAccessibilityElement = false
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        field.addTarget(context.coordinator, action: #selector(Coordinator.ended(_:)), for: .editingDidEnd)
        return field
    }

    func updateUIView(_ field: EmojiTextField, context: Context) {
        context.coordinator.parent = self
        let wanted = isActive
        DispatchQueue.main.async {
            if wanted, !field.isFirstResponder {
                field.becomeFirstResponder()
            } else if !wanted, field.isFirstResponder {
                field.resignFirstResponder()
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: EmojiField

        init(_ parent: EmojiField) { self.parent = parent }

        @objc func changed(_ field: UITextField) {
            let text = field.text ?? ""
            guard !text.isEmpty else { return }
            field.text = ""
            guard let emoji = EmojiPicker.firstEmoji(in: text) else { return }
            parent.onPick(emoji)
            field.resignFirstResponder()
        }

        @objc func ended(_ field: UITextField) {
            field.text = ""
            if parent.isActive { parent.isActive = false }
        }
    }
}
#elseif os(macOS)
import AppKit

private struct EmojiField: NSViewRepresentable {
    @Binding var isActive: Bool
    let onPick: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(frame: .zero)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.textColor = .clear
        field.delegate = context.coordinator
        field.setAccessibilityElement(false)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        let wanted = isActive
        DispatchQueue.main.async {
            guard let window = field.window else { return }
            let focused = field.currentEditor() != nil
            if wanted, !focused {
                window.makeFirstResponder(field)
                NSApp.orderFrontCharacterPalette(nil)
            } else if !wanted, focused {
                window.makeFirstResponder(nil)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: EmojiField

        init(_ parent: EmojiField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            let text = field.stringValue
            guard !text.isEmpty else { return }
            field.stringValue = ""
            guard let emoji = EmojiPicker.firstEmoji(in: text) else { return }
            parent.onPick(emoji)
            field.window?.makeFirstResponder(nil)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            (notification.object as? NSTextField)?.stringValue = ""
            if parent.isActive { parent.isActive = false }
        }
    }
}
#endif

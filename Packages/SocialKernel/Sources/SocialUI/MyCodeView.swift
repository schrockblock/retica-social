import SwiftUI
import SocialKernel
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// My ID as a QR code plus the same text to copy or share. The payload is the `lxma://` contact
/// URI, so ReticaMsgr scans it too. Adapted from ReTiCAMsgr's `AddressView`. Embed it in the
/// presenter's own navigation container; it sets only a title.
public struct MyCodeView: View {
    let uri: String
    let name: String?
    let caption: String
    let title: String
    @State private var copied = false

    public static let contactCaption = "Scan this code to add me as a friend"
    public static let groupCaption = "Scan this code to join the group"

    public init(uri: String, name: String? = nil, caption: String = MyCodeView.contactCaption,
                title: String = "My code") {
        self.uri = uri
        self.name = name
        self.caption = caption
        self.title = title
    }

    /// A public group's code ("Share code"): the same QR, text, Copy and Share as my ID code.
    public init(link: GroupLink) {
        self.init(uri: link.uri, name: link.pointer.name, caption: Self.groupCaption, title: "Share code")
    }

    public init(contact: ContactID, name: String? = nil) {
        self.init(uri: contact.uri, name: name)
    }

    public var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 8) {
                    if let name, !name.isEmpty {
                        Text(name).font(.title2.weight(.semibold))
                    }
                    Text(caption)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                if let image = QRCodeImage.image(from: uri) {
                    image
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 220, height: 220)
                        .padding(16)
                        // Explicit white backing keeps the code scannable in dark mode.
                        .background(.white, in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityLabel(title == "My code" ? "My ID code" : "Group code")
                        .accessibilityIdentifier("myCode.qr")
                }

                // A code has no words, and SwiftUI's line breaker hyphenates long runs (a hyphen
                // read or retyped from the screen breaks the code). So it is laid out as fixed
                // lines of `lineLength` characters, each kept on one line; Copy and Share carry
                // the whole code.
                VStack(spacing: 2) {
                    ForEach(Array(Self.lines(of: uri).enumerated()), id: \.offset) { _, line in
                        Text(verbatim: line)
                            .lineLimit(1)
                            .fixedSize(horizontal: false, vertical: true)
                            .minimumScaleFactor(0.5)
                    }
                }
                .font(.system(.footnote, design: .monospaced))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(uri)
                .padding()
                    .frame(maxWidth: .infinity)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                    .padding(.horizontal)
                    .accessibilityIdentifier("myCode.text")

                HStack(spacing: 12) {
                    Button {
                        copyToPasteboard(uri)
                        copied = true
                    } label: {
                        Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("myCode.copy")

                    ShareLink(item: uri) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(.vertical, 32)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(title)
    }

    /// Characters per line of the code as text.
    static let lineLength = 32

    /// `text` cut into lines of `lineLength` characters (the last may be shorter). Joined, they
    /// are `text` exactly: nothing added, nothing dropped.
    static func lines(of text: String) -> [String] {
        var lines: [String] = []
        var rest = Substring(text)
        while !rest.isEmpty {
            lines.append(String(rest.prefix(lineLength)))
            rest = rest.dropFirst(lineLength)
        }
        return lines
    }
}

func copyToPasteboard(_ string: String) {
    #if canImport(UIKit)
    UIPasteboard.general.string = string
    #elseif canImport(AppKit)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(string, forType: .string)
    #endif
}

func stringFromPasteboard() -> String? {
    #if canImport(UIKit)
    UIPasteboard.general.string
    #elseif canImport(AppKit)
    NSPasteboard.general.string(forType: .string)
    #else
    nil
    #endif
}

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
    @State private var copied = false

    public init(uri: String, name: String? = nil) {
        self.uri = uri
        self.name = name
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
                    Text("Scan this code to add me as a friend")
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
                        .accessibilityLabel("My ID code")
                        .accessibilityIdentifier("myCode.qr")
                }

                Text(uri)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .multilineTextAlignment(.center)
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
        .navigationTitle("My code")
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

import SwiftUI
#if os(iOS)
import VisionKit
#endif

/// Scans a QR code and calls `onScanned` once with its text.
///
/// On iOS it shows VisionKit's live `DataScannerViewController` when the device has a usable
/// camera, and a paste field otherwise (the simulator, a denied permission). On macOS it is a paste
/// field. `check` vets each candidate: return an error caption to keep scanning (for example "That's
/// your own code"), or nil to accept it. Adapted from ReTiCAMsgr's `QRScannerView`, with the payload
/// check moved to the caller so this view stays free of feature logic. Embed it in the presenter's
/// own navigation container.
public struct QRScannerView: View {
    let check: (String) -> String?
    let onScanned: (String) -> Void

    @State private var caption: String?
    @State private var delivered = false
    @State private var startFailed = false
    @State private var pasted = ""

    public init(check: @escaping (String) -> String? = { _ in nil }, onScanned: @escaping (String) -> Void) {
        self.check = check
        self.onScanned = onScanned
    }

    public var body: some View {
        Group {
            if cameraAvailable {
                cameraContent
            } else {
                pasteContent(intro: unavailableIntro)
            }
        }
        .navigationTitle("Scan code")
    }

    private var cameraAvailable: Bool {
        #if os(iOS)
        DataScannerViewController.isSupported && DataScannerViewController.isAvailable && !startFailed
        #else
        false
        #endif
    }

    private var unavailableIntro: String {
        #if os(iOS)
        startFailed
            ? "The camera couldn't start. Check ReticaSocial's camera permission in Settings, or paste their code."
            : "Scanning isn't available on this device. Paste their code instead."
        #else
        "Paste the code they copied from their My code screen."
        #endif
    }

    /// Returns true when the payload was accepted and scanning should stop.
    private func handle(_ payload: String) -> Bool {
        guard !delivered else { return true }
        if let problem = check(payload) {
            caption = problem
            return false
        }
        caption = nil
        delivered = true
        onScanned(payload)
        return true
    }

    @ViewBuilder
    private var cameraContent: some View {
        #if os(iOS)
        ZStack(alignment: .bottom) {
            DataScannerRepresentable(
                onPayload: handle,
                onStartFailure: { startFailed = true }
            )
            .ignoresSafeArea(edges: .bottom)

            if let caption {
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(8)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                    .padding(.bottom, 24)
                    .accessibilityIdentifier("scanner.caption")
            }
        }
        #else
        EmptyView()
        #endif
    }

    private func pasteContent(intro: String) -> some View {
        Form {
            Section {
                TextField("lxma://…", text: $pasted, axis: .vertical)
                    .font(.system(.body, design: .monospaced))
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .lineLimit(3...6)
                    .accessibilityIdentifier("scanner.pasteField")
                    .onSubmit { submitPasted() }
            } header: {
                Text("Their code")
            } footer: {
                if let caption {
                    Text(caption).foregroundStyle(.red)
                } else {
                    Text(intro)
                }
            }
            Section {
                Button {
                    if let text = stringFromPasteboard() { pasted = text }
                } label: {
                    Label("Paste from clipboard", systemImage: "doc.on.clipboard")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("scanner.paste")
                Button {
                    submitPasted()
                } label: {
                    Text("Use this code")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .disabled(pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || delivered)
                .accessibilityIdentifier("scanner.submit")
            }
        }
    }

    private func submitPasted() {
        let text = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        _ = handle(text)
    }
}

#if os(iOS)
/// A thin wrapper around VisionKit's live QR scanner.
private struct DataScannerRepresentable: UIViewControllerRepresentable {
    let onPayload: @MainActor (String) -> Bool
    let onStartFailure: @MainActor () -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let controller = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isPinchToZoomEnabled: false,
            isGuidanceEnabled: true,
            isHighlightingEnabled: true
        )
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {
        guard !context.coordinator.hasStopped, !controller.isScanning else { return }
        do {
            try controller.startScanning()
        } catch {
            onStartFailure()
        }
    }

    /// Stops the capture session on every teardown that is not a successful scan (Cancel, swipe to
    /// dismiss, the parent closing); a successful scan stops it in the delegate below.
    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
        controller.stopScanning()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onPayload: onPayload)
    }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onPayload: @MainActor (String) -> Bool
        private(set) var hasStopped = false

        init(onPayload: @escaping @MainActor (String) -> Bool) {
            self.onPayload = onPayload
        }

        func dataScanner(
            _ dataScanner: DataScannerViewController,
            didAdd addedItems: [RecognizedItem],
            allItems: [RecognizedItem]
        ) {
            guard !hasStopped else { return }
            for case let .barcode(barcode) in addedItems {
                guard let payload = barcode.payloadStringValue else { continue }
                if onPayload(payload) {
                    hasStopped = true
                    dataScanner.stopScanning()
                }
                break
            }
        }
    }
}
#endif

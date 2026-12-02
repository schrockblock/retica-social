import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins

/// Renders a string as a QR code with CoreImage's `qrCodeGenerator`. Platform-neutral: it yields a
/// `CGImage` and a SwiftUI `Image`, so the same code runs on iOS and macOS. Adapted from
/// ReTiCAMsgr's `QRCodeImage`.
public enum QRCodeImage {
    /// The code scaled up by `scale` so each module stays crisp; nil if CoreImage fails.
    public static func cgImage(from string: String, scale: CGFloat = 8) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale)) else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }

    public static func image(from string: String, scale: CGFloat = 8) -> Image? {
        guard let cgImage = cgImage(from: string, scale: scale) else { return nil }
        return Image(decorative: cgImage, scale: 1)
    }
}

import CoreImage.CIFilterBuiltins

enum QRCode {
    /// Black on white and larger than it is shown, so its edges stay sharp.
    static func image(_ text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage?.samplingNearest().transformed(by: CGAffineTransform(scaleX: 12, y: 12)) else { return nil }
        return CIContext().createCGImage(image, from: image.extent)
    }
}

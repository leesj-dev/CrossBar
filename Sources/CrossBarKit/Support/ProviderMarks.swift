import AppKit
import SwiftUI

struct ProviderIcon: View {
    let id: String
    let side: CGFloat
    var inset: CGFloat = 0.14

    var body: some View {
        Image(nsImage: ProviderMarks.image(for: id, side: side, inset: inset))
            .renderingMode(.template)
            .foregroundStyle(Theme.iconGray)
    }
}

/// An account's initials, punched out of its menu bar mark, the one place the mark stands without the
/// account's name beside it. The view holding both needs a `compositingGroup` for the cut-out to work.
struct AccountBadge: View {
    let text: String

    static let overhang = CGSize(width: 5, height: 2.5)

    var body: some View {
        ZStack {
            Capsule().fill(Color.black)
                .padding(-1.25)
                .blendMode(.destinationOut)
            Capsule().fill(Color.black)
            Text(text)
                .font(.system(size: 6.5, weight: .heavy))
                .padding(.horizontal, 2)
                .frame(minWidth: 8, minHeight: 8)
                .foregroundStyle(Color.black)
                .blendMode(.destinationOut)
        }
        .fixedSize()
    }
}

/// An account's provider mark.
struct AccountIcon: View {
    let provider: Provider
    let side: CGFloat
    var inset: CGFloat = 0.14

    var body: some View {
        ProviderIcon(id: provider.icon, side: side, inset: inset)
    }
}

struct ProviderMark {
    let rep: NSImageRep
    let bounds: CGRect

    init?(contentsOf url: URL) {
        guard let rep = NSImage(contentsOf: url)?.representations.first, rep.size.width > 0, rep.size.height > 0 else { return nil }
        let pixels = 1024
        guard
            let raster = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0
            ),
            let context = NSGraphicsContext(bitmapImageRep: raster)
        else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        rep.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
        NSGraphicsContext.restoreGraphicsState()
        guard let cgImage = raster.cgImage, let box = MenuBarStripRenderer.visibleBounds(of: cgImage) else { return nil }
        let unit = CGSize(width: rep.size.width / CGFloat(pixels), height: rep.size.height / CGFloat(pixels))
        self.rep = rep
        self.bounds = CGRect(
            x: box.minX * unit.width,
            y: (CGFloat(pixels) - box.maxY) * unit.height,
            width: box.width * unit.width,
            height: box.height * unit.height
        )
    }

    func fitted(side: CGFloat, inset: CGFloat, trimWidth: Bool = false) -> NSImage {
        let targetSide = side * (1 - 2 * inset)
        let scale = min(targetSide / bounds.width, targetSide / bounds.height)
        let width = trimWidth ? ceil(bounds.width * scale * 2) / 2 : side
        let fitted = NSImage(size: NSSize(width: width, height: side), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            context.translateBy(x: rect.midX - bounds.midX * scale, y: rect.midY - bounds.midY * scale)
            context.scaleBy(x: scale, y: scale)
            rep.draw(in: NSRect(origin: .zero, size: rep.size))
            context.restoreGState()
            return true
        }
        fitted.isTemplate = true
        return fitted
    }
}

@MainActor
enum ProviderMarks {
    private static var marks: [String: ProviderMark] = [:]
    private static var images: [String: NSImage] = [:]

    static func mark(for id: String) -> ProviderMark {
        if let cached = marks[id] { return cached }
        guard
            let url = Bundle.crossBarResources.url(forResource: id, withExtension: "svg", subdirectory: "ProviderIcons"),
            let mark = ProviderMark(contentsOf: url)
        else { preconditionFailure("The bundled mark \(id).svg failed to load") }
        marks[id] = mark
        return mark
    }

    static func image(for id: String, side: CGFloat, inset: CGFloat, trimWidth: Bool = false) -> NSImage {
        let key = "\(id)@\(side)@\(inset)@\(trimWidth)"
        if let cached = images[key] { return cached }
        let image = mark(for: id).fitted(side: side, inset: inset, trimWidth: trimWidth)
        images[key] = image
        return image
    }
}

import AppKit
import SwiftUI

@MainActor
enum MenuBarStripRenderer {
    static func image(for content: MenuBarContent) -> NSImage? {
        guard !content.isEmpty else { return nil }
        let scale: CGFloat = 2
        guard let rendered = render(MenuBarTextStrip(content: content), scale: scale) else { return nil }
        // A badge hangs below its mark only, so centring on everything drawn would lift the marks and values.
        let centring = content.showsBadges
            ? render(MenuBarTextStrip(content: content, drawsBadges: false), scale: scale) : nil
        let cgImage = trimmedToVisibleContent(rendered, centredOn: centring ?? rendered) ?? rendered
        let image = NSImage(
            cgImage: cgImage,
            size: NSSize(width: CGFloat(cgImage.width) / scale, height: CGFloat(cgImage.height) / scale)
        )
        image.isTemplate = true
        image.accessibilityDescription = content.accessibilityText
        return image
    }

    static var appIcon: NSImage {
        ProviderMarks.image(for: "crossbar", side: 18, inset: 0.08)
    }

    private static func render(_ strip: MenuBarTextStrip, scale: CGFloat) -> CGImage? {
        let renderer = ImageRenderer(content: strip)
        renderer.scale = scale
        return renderer.cgImage
    }

    /// Trims the transparent margins, keeping the vertical middle of `reference`'s artwork in the middle
    /// of the result. Both images share one layout.
    nonisolated static func trimmedToVisibleContent(_ image: CGImage, centredOn reference: CGImage) -> CGImage? {
        guard let bounds = image.visibleBounds(), let middle = reference.visibleBounds()?.midY else { return nil }
        let reach = max(middle - bounds.minY, bounds.maxY - middle)
        let trimmed = CGRect(x: bounds.minX, y: middle - reach, width: bounds.width, height: reach * 2)
        return image.cropping(to: trimmed)
    }
}

struct MenuBarTextStrip: View {
    let content: MenuBarContent
    /// Off skips drawing the badges and keeps the layout, room for them included.
    var drawsBadges = true

    var body: some View {
        HStack(spacing: 11) {
            ForEach(content.groups) { group in
                HStack(spacing: markSpacing(group)) {
                    glyph(group.card.icon)
                        .overlay(alignment: .bottomTrailing) {
                            if drawsBadges, group.hasBadge, let badge = group.card.badge {
                                AccountBadge(text: badge)
                                    .offset(x: AccountBadge.overhang.width, y: AccountBadge.overhang.height)
                            }
                        }
                        .compositingGroup()
                        // The renderer draws only inside layout bounds, so reserve the badge's overhang
                        // (vertically on both sides, keeping the mark centred on its values) or it is cut off.
                        .padding(.trailing, group.hasBadge ? AccountBadge.overhang.width : 0)
                        .padding(.vertical, group.hasBadge ? AccountBadge.overhang.height : 0)
                    HStack(spacing: 6) {
                        ForEach(Array(group.columns.enumerated()), id: \.offset) { _, column in
                            values(column)
                        }
                    }
                }
            }
        }
        .foregroundStyle(.black)
        .monospacedDigit()
        .padding(.horizontal, 2)
        .padding(.vertical, 1)
        .fixedSize()
        .compositingGroup()
    }

    /// The "1" of "100%" carries its own blank edge, so it sits a point closer.
    private func markSpacing(_ group: MenuBarContent.Group) -> CGFloat {
        group.columns.first?.contains { $0.value == "100%" } == true ? 4 : 5
    }

    /// No labels, read by position: one value as a single larger figure, two stacked on tight lines.
    @ViewBuilder
    private func values(_ values: [MenuBarContent.Value]) -> some View {
        if values.count <= 1 {
            Text(values.first?.value ?? "")
                .font(.system(size: 12, weight: .bold))
        } else {
            VStack(alignment: .trailing, spacing: -2) {
                ForEach(values) { Text($0.value) }
            }
            .font(.system(size: 9, weight: .semibold))
            .fixedSize()
        }
    }

    private static let glyphSide: CGFloat = 16

    private func glyph(_ icon: String) -> some View {
        Image(nsImage: ProviderMarks.image(for: icon, side: Self.glyphSide, inset: 0.04, trimWidth: true))
            .renderingMode(.template)
            .foregroundStyle(Color.black)
    }
}

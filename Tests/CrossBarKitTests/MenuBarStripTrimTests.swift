import XCTest
@testable import CrossBarKit

/// Covers the Text strip's transparent-margin trim: `visibleBounds(of:)` finds the opaque pixel box in
/// `CGImage.cropping(to:)`'s coordinate space (top-left origin — an off-center mark pins the
/// orientation), and `image(for:)` ships with zero transparent margins so the status item hugs its
/// artwork and the menu bar's own padding is the only gap next to neighboring items.
@MainActor
final class MenuBarStripTrimTests: XCTestCase {
    func testVisibleBoundsFindsOffCenterContent() throws {
        let image = try makeImage(width: 20, height: 10, opaqueRect: CGRect(x: 4, y: 1, width: 3, height: 2))

        let bounds = try XCTUnwrap(MenuBarStripRenderer.visibleBounds(of: image))
        XCTAssertEqual(bounds, CGRect(x: 4, y: 1, width: 3, height: 2))

        let trimmed = try XCTUnwrap(MenuBarStripRenderer.trimmedToVisibleContent(image, centredOn: image))
        XCTAssertEqual(MenuBarStripRenderer.visibleBounds(of: trimmed), CGRect(x: 0, y: 0, width: 3, height: 2))
    }

    func testVisibleBoundsNilForFullyTransparentImage() throws {
        let image = try makeImage(width: 8, height: 8, opaqueRect: nil)
        XCTAssertNil(MenuBarStripRenderer.visibleBounds(of: image))
        XCTAssertNil(MenuBarStripRenderer.trimmedToVisibleContent(image, centredOn: image))
    }

    func testTextImageHasNoTransparentMargins() throws {
        let content = MenuBarContent(accounts: [account("claude", ["99%", "87%"])])

        let image = try XCTUnwrap(MenuBarStripRenderer.image(for: content))
        var rect = CGRect(origin: .zero, size: image.size)
        let cgImage = try XCTUnwrap(image.cgImage(forProposedRect: &rect, context: nil, hints: nil))
        let bounds = try XCTUnwrap(MenuBarStripRenderer.visibleBounds(of: cgImage))

        XCTAssertEqual(bounds, CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        XCTAssertTrue(image.isTemplate)
        XCTAssertEqual(image.accessibilityDescription, content.accessibilityText)
    }

    func testTrimmingKeepsTheReferenceCentredWhenMoreIsDrawnBelowIt() throws {
        let reference = try makeImage(width: 20, height: 20, opaqueRect: CGRect(x: 4, y: 7, width: 6, height: 6))
        let taller = try makeImage(width: 20, height: 20, opaqueRect: CGRect(x: 4, y: 7, width: 6, height: 9))

        let trimmed = try XCTUnwrap(MenuBarStripRenderer.trimmedToVisibleContent(taller, centredOn: reference))
        XCTAssertEqual(trimmed.height, 12)
        XCTAssertEqual(MenuBarStripRenderer.visibleBounds(of: trimmed), CGRect(x: 0, y: 3, width: 6, height: 9))
    }

    /// The status item centres the image, so the values must sit in its middle with or without a badge.
    func testABadgeDoesNotLiftTheValuesOffTheMiddle() throws {
        for values in [["99%"], ["99%", "87%"], ["100%", "8%"]] {
            for badge in [nil, "P", "WO"] {
                let content = MenuBarContent(accounts: [account("claude", values, badge: badge)])
                let image = try XCTUnwrap(MenuBarStripRenderer.image(for: content))
                var rect = CGRect(origin: .zero, size: image.size)
                let strip = try XCTUnwrap(image.cgImage(forProposedRect: &rect, context: nil, hints: nil))
                let trailing = try XCTUnwrap(strip.cropping(to: CGRect(x: strip.width - 16, y: 0, width: 16, height: strip.height)))
                let ink = try XCTUnwrap(MenuBarStripRenderer.visibleBounds(of: trailing))

                XCTAssertEqual(ink.midY, CGFloat(strip.height) / 2, accuracy: 1, "\(values) with badge \(badge ?? "none")")
            }
        }
    }

    func testTheStripFitsTheMenuBarWithABadgeAndTwoStackedValues() throws {
        let plain = MenuBarContent(accounts: [account("claude", ["99%"])])
        let badged = MenuBarContent(accounts: [
            account("claude@1", ["99%", "100%"], badge: "WO"),
            account("claude@2", ["12%", "8%"], badge: "P")
        ])

        for content in [plain, badged] {
            let image = try XCTUnwrap(MenuBarStripRenderer.image(for: content))
            XCTAssertLessThanOrEqual(image.size.height, Self.menuBarHeight, content.accessibilityText)
        }
    }

    func testEachAccountWidensTheStripAndItsTwoValuesStackRatherThanSitSideBySide() throws {
        let one = MenuBarContent(accounts: [account("claude", ["99%"])])
        let stacked = MenuBarContent(accounts: [account("claude", ["99%", "87%"])])
        let two = MenuBarContent(accounts: [account("claude", ["99%", "87%"]), account("codex", ["99%", "87%"])])

        let widths = try [one, stacked, two].map { try XCTUnwrap(MenuBarStripRenderer.image(for: $0)).size.width }
        XCTAssertLessThan(widths[1], widths[0] * 1.5, "two values of one account drew side by side")
        XCTAssertGreaterThan(widths[2], widths[1] * 1.5, "the second account drew nothing")
    }

    /// The system menu bar, with the room it leaves on a Mac without a notch.
    private static let menuBarHeight: CGFloat = 22

    private func account(_ id: String, _ values: [String], badge: String? = nil) -> MenuBarContent.Account {
        let labels = ["Session", "Weekly"]
        return MenuBarContent.Account(
            provider: Provider(id: id, kind: id.hasPrefix("codex") ? .codex : .claude, badge: badge),
            values: values.enumerated().map { MenuBarContent.Value(id: "\(id).\($0.offset)", label: labels[$0.offset], value: $0.element) }
        )
    }

    /// Draws an optional opaque rect (given in top-left-origin pixel coordinates) on a transparent
    /// canvas. The fill converts to the context's bottom-left-origin user space, so the produced
    /// `CGImage` has the block exactly where the test expects it.
    private func makeImage(width: Int, height: Int, opaqueRect: CGRect?) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        if let rect = opaqueRect {
            context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: rect.minX, y: CGFloat(height) - rect.maxY, width: rect.width, height: rect.height))
        }
        return try XCTUnwrap(context.makeImage())
    }
}

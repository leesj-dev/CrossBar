import AppKit
import SwiftUI
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class PanelContentHeightTests: QuietWindowTestCase {
    func testThePanelFitsSettingsAndResizesWithTheSlideBackToTheDashboard() async throws {
        let hosted = try await openWithController(accounts: ["Personal"])
        try await waitUntil { self.fitsContent(hosted) }
        let dashboard = try XCTUnwrap(scrollViews(in: hosted.host).first)
        let top = hosted.panel.frame.maxY

        withAnimation(Motion.modeSwitch) { hosted.popover.screen = .settings }
        try await waitUntil {
            self.fitsContent(hosted) && scrollViews(in: hosted.host).first !== dashboard
        }
        let settings = try XCTUnwrap(scrollViews(in: hosted.host).first)
        let resting = hosted.panel.frame.height
        let barHeight = settings.contentInsets.top
        XCTAssertGreaterThan(barHeight, 0)

        // The old pager dropped the outgoing screen on the first frame. On macOS 15 it could also leave
        // the panel at that screen's height until the slide was over.
        withAnimation(Motion.modeSwitch) { hosted.popover.screen = .dashboard }
        try await waitUntil {
            let x = hosted.host.convert(settings.bounds, from: settings).minX
            return x > 0 && x < hosted.host.bounds.width
                && settings.contentInsets.top == barHeight
                && abs(hosted.panel.frame.height - resting) > 1
        }
        // Settings stays mounted out of sight after a visit, so the dashboard is the other page.
        try await waitUntil {
            guard let back = scrollViews(in: hosted.host).first(where: { $0 !== settings }),
                  hosted.host.convert(back.bounds, from: back).minX == 0 else { return false }
            return abs(hosted.panel.frame.height - self.contentHeight(of: back)) <= 1
        }
        XCTAssertEqual(hosted.panel.frame.maxY, top)
    }

    func testAnOverTallDashboardRestsAtTheCap() async throws {
        let visible = try XCTUnwrap(NSScreen.main).visibleFrame
        let hosted = try await openWithController(accounts: (0...Int(visible.height / 80)).map { "Account \($0)" })
        let cap = floor(visible.height * 0.85)
        try await waitUntil {
            guard let height = self.contentHeight(hosted.host) else { return false }
            return height > cap && abs(hosted.panel.frame.height - cap) <= 1
        }
    }

    /// A tab switch eases the panel to the new tab's height at the navigation pace, in one direction: it
    /// neither snaps to a remembered height and then again to the measured one, nor springs past the target.
    func testATabSwitchEasesThePanelOnceToTheNewHeight() async throws {
        let hosted = try await openWithController(accounts: ["Personal", "Work", "Team"])
        try await waitUntil(timeout: .seconds(10)) { hosted.limitsStore.refreshingCardIDs.isEmpty && self.fitsContent(hosted) }
        let from = hosted.popover.dashboardTab
        let to: DashboardTab = from == .usage ? .models : .usage
        let start = hosted.panel.frame.height
        nonisolated(unsafe) var heights: [CGFloat] = []
        let panel = hosted.panel
        let observer = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: panel, queue: nil) { _ in
            MainActor.assumeIsolated { heights.append(panel.frame.height) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let segmentWidth = (PanelMetrics.width - 2 * PanelMetrics.margin) / CGFloat(DashboardTab.allCases.count)
        let index = CGFloat(DashboardTab.allCases.firstIndex(of: to) ?? 0)
        let clicked = ContinuousClock.now
        click(CGPoint(x: PanelMetrics.margin + segmentWidth * (index + 0.5), y: PanelMetrics.margin + 14), hosted.panel, hosted.host)
        try await waitUntil { hosted.popover.dashboardTab == to && abs(hosted.panel.frame.height - start) > 1 }
        try await waitUntil { self.fitsContent(hosted) }
        let settled = ContinuousClock.now - clicked
        try await Task.sleep(for: .milliseconds(300))

        let path = [start] + heights
        let steps = zip(path, path.dropFirst()).map { $1 - $0 }.filter { abs($0) > 0.5 }
        XCTAssertTrue(steps.allSatisfy { $0 > 0 } || steps.allSatisfy { $0 < 0 }, "the panel changed direction: \(path)")
        XCTAssertLessThan(settled, .milliseconds(600), "the panel took \(settled) to settle: \(path)")
    }

    /// A screen switch slides at AppKit's 0.25 s pace and drops the outgoing screen when it ends. The
    /// old spring kept both screens up for about 0.6 s, with a wobble at the end.
    func testAScreenSlideEndsAtTheNavigationPace() async throws {
        let hosted = try await openWithController(accounts: ["Personal"])
        try await waitUntil { self.fitsContent(hosted) }

        let started = ContinuousClock.now
        hosted.popover.toggle(.settings)
        try await waitUntil { scrollViews(in: hosted.host).count == 2 }
        try await waitUntil { scrollViews(in: hosted.host).count == 1 }

        XCTAssertLessThan(ContinuousClock.now - started, .milliseconds(550))
    }

    private func fitsContent(_ hosted: HostedPopover) -> Bool {
        guard let height = contentHeight(hosted.host) else { return false }
        return abs(hosted.panel.frame.height - height) <= 1
    }

    private func contentHeight(_ host: NSView) -> CGFloat? {
        let pages = scrollViews(in: host)
        guard pages.count == 1, let page = pages.first, page.documentView != nil else { return nil }
        return contentHeight(of: page)
    }

    private func contentHeight(of page: NSScrollView) -> CGFloat {
        ((page.documentView?.frame.height ?? 0) + page.contentInsets.top + page.contentInsets.bottom).rounded()
    }

    private func openWithController(accounts: [String]) async throws -> HostedPopover {
        let hosted = try await hostPopover(accounts: accounts)
        let popover = hosted.popover
        let controller = PanelHeightController(
            panel: hosted.panel, defaults: hosted.defaults, currentScreen: { popover.screen }, currentTab: { popover.dashboardTab }
        )
        controller.installBridge()
        addTeardownBlock { withExtendedLifetime(controller) {} }
        let visible = try XCTUnwrap(NSScreen.main).visibleFrame
        let button = NSRect(x: visible.minX + 100, y: (NSScreen.screens.map(\.frame.maxY).max() ?? 0) + 3_000, width: 20, height: 20)
        controller.prepareForOpening(below: button, tab: .usage)
        hosted.open()
        XCTAssertEqual(hosted.panel.frame.maxY, (button.minY - PanelGeometry.topGap).rounded(.down))
        XCTAssertFalse(NSScreen.screens.contains { $0.frame.intersects(hosted.panel.frame) })
        return hosted
    }
}

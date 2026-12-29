import AppKit
import CrossBarSessions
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
        try await waitUntilOpened(hosted)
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

    /// The Sessions tab's rows are lazy, so a page that grew with the panel would lay them out again for each
    /// frame, and the panel and the tab thumb would stutter. The page has the tab's full height at once instead.
    func testThePageKeepsItsHeightWhileThePanelGrowsToTheSessionsTab() async throws {
        var seenGrowing: Set<Int> = []
        // A slow Mac can miss the whole way there.
        for _ in 1...4 where seenGrowing.count < 2 {
            let hosted = try await openWithController(accounts: ["Personal"], sessions: Self.sessions)
            try await waitUntilOpened(hosted)
            let start = hosted.panel.frame.height

            // Its height is unknown on the first visit and remembered on the second.
            for visit in 1...2 {
                hosted.popover.dashboardTab = .sessions
                let clicked = ContinuousClock.now
                var grew: Duration?
                var growing: [(panel: CGFloat, page: NSRect)] = []
                try await waitUntil(timeout: .seconds(10)) {
                    let panel = hosted.panel.frame.height
                    if panel > start + 1 {
                        grew = grew ?? ContinuousClock.now - clicked
                        growing.append((panel, self.page(in: hosted)))
                    }
                    return growing.count > 20 && growing.suffix(20).allSatisfy { $0.panel == panel }
                }
                let end = hosted.panel.frame.height
                let during = growing.filter { $0.panel < end - 1 }
                // A first layout that outlasts the switch leaves nothing to ease.
                if !during.isEmpty || grew.map({ $0 > .milliseconds(400) }) == true { seenGrowing.insert(visit) }
                XCTAssertTrue(
                    during.allSatisfy { abs($0.page.height - end) <= 1 && $0.page.minY == 0 },
                    "visit \(visit): the page changed on the way to \(end): \(during)"
                )

                // Afterwards it follows the panel again.
                try await waitUntil {
                    // The app can set its own height again until the switch has settled.
                    if hosted.panel.frame.height != end - 40 {
                        hosted.panel.setContentSize(NSSize(width: PanelMetrics.width, height: end - 40))
                    }
                    return abs(self.page(in: hosted).height - (end - 40)) <= 1
                }

                hosted.popover.dashboardTab = .usage
                try await waitUntil { abs(hosted.panel.frame.height - start) <= 1 && self.fitsContent(hosted) }
            }
            hosted.panel.orderOut(nil)
        }
        XCTAssertEqual(seenGrowing, [1, 2], "the visits on which the panel was seen to ease to the tab's height")
    }

    /// The first height of the tab's lazy rows is an estimate, which SwiftUI corrects several times in the same frame.
    func testThePanelFitsAFewSessionsOnTheFirstVisit() async throws {
        for (accounts, sessions, reduceMotion) in [(1, 4, false), (3, 5, false), (3, 5, true)] {
            let hosted = try await openWithController(
                accounts: (1...accounts).map { "Account \($0)" }, sessions: Array(Self.sessions.prefix(sessions)), reduceMotion: reduceMotion
            )
            try await waitUntilOpened(hosted)
            hosted.popover.dashboardTab = .sessions
            try await Task.sleep(for: .milliseconds(700))
            // Longer on a slow Mac. The assertion says which height is wrong.
            for _ in 1...100 where !fitsContent(hosted) { try await Task.sleep(for: .milliseconds(20)) }
            let panel = hosted.panel.frame.height, page = contentHeight(hosted.host) ?? 0
            XCTAssertEqual(panel, page, accuracy: 1, "\(accounts) accounts, \(sessions) sessions, Reduce Motion \(reduceMotion)")
            hosted.panel.orderOut(nil)
        }
    }

    /// The panel takes its size in one step while it opens, and still has to end at the height of all the rows.
    func testThePanelFitsAFewSessionsPickedAsItOpens() async throws {
        for (accounts, sessions) in [(1, 4), (3, 5), (3, 3), (2, 6), (1, 8)] {
            let hosted = try await openWithController(
                accounts: (1...accounts).map { "Account \($0)" }, sessions: Array(Self.sessions.prefix(sessions))
            )
            try await Task.sleep(for: .milliseconds(50))
            hosted.popover.dashboardTab = .sessions
            try await Task.sleep(for: .milliseconds(700))
            for _ in 1...50 where !fitsContent(hosted) { try await Task.sleep(for: .milliseconds(20)) }
            let panel = hosted.panel.frame.height, page = contentHeight(hosted.host) ?? 0
            XCTAssertEqual(panel, page, accuracy: 1, "\(accounts) accounts, \(sessions) sessions")
            hosted.panel.orderOut(nil)
        }
    }

    /// The panel opens on the Sessions tab at the height that tab had with fewer sessions.
    func testThePanelFitsTheSessionsItOpensOn() async throws {
        for (accounts, sessions) in [(1, 4), (3, 5), (3, 3), (2, 6), (1, 8)] {
            let hosted = try await openWithController(
                accounts: (1...accounts).map { "Account \($0)" }, sessions: Array(Self.sessions.prefix(sessions)), tab: .sessions, height: 200
            )
            XCTAssertEqual(hosted.popover.dashboardTab, .sessions)
            try await Task.sleep(for: .milliseconds(700))
            for _ in 1...50 where !fitsContent(hosted) { try await Task.sleep(for: .milliseconds(20)) }
            let panel = hosted.panel.frame.height, page = contentHeight(hosted.host) ?? 0
            XCTAssertEqual(panel, page, accuracy: 1, "\(accounts) accounts, \(sessions) sessions")
            hosted.panel.orderOut(nil)
        }
    }

    /// The other tab must not keep the height the page was given for the Sessions tab.
    func testLeavingTheSessionsTabWhileThePanelGrowsLetsThePageFollowThePanel() async throws {
        let hosted = try await openWithController(accounts: ["Personal"], sessions: Self.sessions)
        try await waitUntilOpened(hosted)
        let start = hosted.panel.frame.height
        hosted.popover.dashboardTab = .sessions
        try await waitUntil { hosted.panel.frame.height > start + 20 }

        hosted.popover.dashboardTab = .usage
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(page(in: hosted).height, hosted.host.bounds.height, accuracy: 1)
        try await waitUntil { abs(hosted.panel.frame.height - start) <= 1 && self.fitsContent(hosted) }
    }

    /// The footer of the page that is taller than the panel looks as it does once the panel has the page's height.
    func testTheFooterStaysAtThePanelsEdgeWhileThePanelGrowsToTheSessionsTab() async throws {
        let hosted = try await openWithController(accounts: ["Personal"], sessions: Self.sessions)
        try await waitUntilOpened(hosted)
        let start = hosted.panel.frame.height
        var growing: [NSColor?]?
        // A slow Mac can miss the whole way there.
        for _ in 1...5 where growing == nil {
            hosted.popover.dashboardTab = .usage
            try await waitUntil { abs(hosted.panel.frame.height - start) <= 1 && self.fitsContent(hosted) }
            hosted.popover.dashboardTab = .sessions
            try await waitUntil { hosted.panel.frame.height > start + 20 }
            let pixels = try footer(of: hosted)
            let height = hosted.host.bounds.height
            try await Task.sleep(for: .milliseconds(600))
            if hosted.host.bounds.height > height + 20 { growing = pixels }
        }
        XCTAssertEqual(try XCTUnwrap(growing, "the panel was never seen growing"), try footer(of: hosted))
    }

    /// Going on to the Sessions tab while the panel still shrinks to a shorter one, the panel is taller than the
    /// Sessions tab for a moment, and the page must fill it.
    func testThePageFillsAPanelThatIsStillTallerThanTheSessionsTab() async throws {
        let hosted = try await openWithController(accounts: (1...14).map { "Account \($0)" }, sessions: Array(Self.sessions.prefix(4)))
        // More accounts than the screen has room for.
        try await waitUntil(timeout: .seconds(10)) { hosted.limitsStore.refreshingCardIDs.isEmpty }
        var heights: [DashboardTab: CGFloat] = [:]
        for tab in [DashboardTab.models, .sessions, .usage] {
            hosted.popover.dashboardTab = tab
            try await Task.sleep(for: .milliseconds(600))
            var latest: [CGFloat] = []
            try await waitUntil(timeout: .seconds(10)) {
                latest.append(hosted.panel.frame.height)
                return latest.count > 20 && Set(latest.suffix(20)).count == 1
            }
            heights[tab] = hosted.panel.frame.height
        }
        let sessions = try XCTUnwrap(heights[.sessions])
        XCTAssertGreaterThan(sessions, try XCTUnwrap(heights[.models]) + 1)
        XCTAssertLessThan(sessions + 60, try XCTUnwrap(heights[.usage]))

        var taller = 0
        // A slow Mac can miss the whole way there.
        for _ in 1...5 where taller == 0 {
            hosted.popover.dashboardTab = .usage
            try await waitUntil(timeout: .seconds(10)) { hosted.panel.frame.height == heights[.usage] }
            hosted.popover.dashboardTab = .models
            try await waitUntil { hosted.panel.frame.height < (heights[.usage] ?? 0) - 10 }
            hosted.popover.dashboardTab = .sessions
            try await Task.sleep(for: .milliseconds(10))
            try await waitUntil(timeout: .seconds(10)) {
                let page = self.page(in: hosted), panel = hosted.host.bounds.height
                if panel > sessions + 1 {
                    taller += 1
                    XCTAssertGreaterThanOrEqual(page.height, panel - 1)
                }
                return abs(panel - sessions) <= 1 && self.fitsContent(hosted)
            }
        }
        XCTAssertGreaterThan(taller, 0, "the panel was never taller than the Sessions tab")
    }

    private func page(in hosted: HostedPopover) -> NSRect {
        hosted.host.layoutSubtreeIfNeeded()
        return scrollViews(in: hosted.host).first.map { hosted.host.convert($0.bounds, from: $0) } ?? .zero
    }

    /// The pixels of the footer's right half, which has its Options button. The left half counts down.
    private func footer(of hosted: HostedPopover) throws -> [NSColor?] {
        let host = hosted.host
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / host.bounds.width
        return (Int(CGFloat(rep.pixelsHigh) - 36 * scale)..<rep.pixelsHigh).flatMap { y in
            (rep.pixelsWide / 2..<rep.pixelsWide).map { rep.colorAt(x: $0, y: y) }
        }
    }

    private static let sessions = (0..<40).map {
        SessionSummary(
            tool: .codex, sessionID: "session-\($0)", title: "Session \($0)", projectPath: "/Projects/example",
            lastActivity: Date(timeIntervalSinceNow: -Double($0) * 600), isRunning: false, device: SessionDevice(id: "mini", name: "Example Mac mini")
        )
    }

    /// A screen switch slides at AppKit's 0.25 s pace and drops the outgoing screen when it ends. The
    /// old spring kept both screens up for about 0.6 s, with a wobble at the end.
    func testAScreenSlideEndsAtTheNavigationPace() async throws {
        let hosted = try await openWithController(accounts: ["Personal"])
        try await waitUntil { self.fitsContent(hosted) }

        hosted.popover.toggle(.settings)
        try await waitUntil { scrollViews(in: hosted.host).count == 2 }
        try await waitUntil { scrollViews(in: hosted.host).count == 1 }

        // Settings is mounted now, which takes a slow Mac a while. A stall slows one slide, a longer pace all of them.
        var slides: [Duration] = []
        for _ in 1...3 {
            hosted.popover.toggle(.settings)
            try await Task.sleep(for: .milliseconds(700))
            XCTAssertEqual(scrollViews(in: hosted.host).count, 2)
            let started = ContinuousClock.now
            hosted.popover.toggle(.settings)
            try await waitUntil { scrollViews(in: hosted.host).count == 1 }
            slides.append(ContinuousClock.now - started)
        }
        XCTAssertLessThan(try XCTUnwrap(slides.min()), .milliseconds(550), "\(slides)")
    }

    /// Waits until the panel no longer takes each new size in one step, as it does for 0.3 s after it opens.
    private func waitUntilOpened(_ hosted: HostedPopover) async throws {
        try await waitUntil(timeout: .seconds(10)) { hosted.limitsStore.refreshingCardIDs.isEmpty && self.fitsContent(hosted) }
        try await Task.sleep(for: .milliseconds(400))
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

    private func openWithController(
        accounts: [String], sessions: [SessionSummary] = [], reduceMotion: Bool = false, tab: DashboardTab = .usage, height: CGFloat? = nil
    ) async throws -> HostedPopover {
        let hosted = try await hostPopover(accounts: accounts, sessions: sessions, reduceMotion: reduceMotion)
        hosted.defaults.set(tab.rawValue, forKey: DashboardTab.defaultKey)
        if let height { hosted.defaults.set(Double(height), forKey: "crossbar.panel.height.dashboard.\(tab.rawValue)") }
        let popover = hosted.popover
        let controller = PanelHeightController(
            panel: hosted.panel, defaults: hosted.defaults, currentScreen: { popover.screen }, currentTab: { popover.dashboardTab }
        )
        controller.installBridge()
        addTeardownBlock { withExtendedLifetime(controller) {} }
        let visible = try XCTUnwrap(NSScreen.main).visibleFrame
        let button = NSRect(x: visible.minX + 100, y: (NSScreen.screens.map(\.frame.maxY).max() ?? 0) + 3_000, width: 20, height: 20)
        controller.prepareForOpening(below: button, tab: tab)
        hosted.open()
        XCTAssertEqual(hosted.panel.frame.maxY, (button.minY - PanelGeometry.topGap).rounded(.down))
        XCTAssertFalse(NSScreen.screens.contains { $0.frame.intersects(hosted.panel.frame) })
        return hosted
    }
}

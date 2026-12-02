import AppKit
import SwiftUI
import XCTest
@testable import CrossBarKit

@MainActor
final class DashboardContentTests: QuietWindowTestCase {
    private final class Frames {
        var byID: [String: CGRect] = [:]
    }

    func testPickingATabGoesBackToTheTop() async throws {
        let defaults = isolatedDefaults()
        let store = AccountStore(defaults: defaults, vault: InMemoryCredentialVault())
        let accounts = ["One", "Two", "Three", "Four", "Five", "Six"].map {
            store.add(kind: .claude, label: $0, credential: .oauth(.init(accessToken: "key"))).cardID
        }
        let container = AppContainer.forTesting(accounts: store, defaults: defaults)
        container.popover.dashboardTab = .usage
        for id in accounts {
            container.dataStore.snapshots[id] = ProviderSnapshot(
                providerID: id, displayName: "Claude", plan: "Ultra",
                lines: ["Session", "Weekly"].map { .progress(label: $0, used: 10, limit: 100, format: .percent) }
            )
        }
        let frames = Frames()
        let view = DashboardView()
            .defaultAppStorage(defaults)
            .onPreferenceChange(ReorderFramePreferenceKey.self) { frames.byID = $0 }
            .environment(\.reduceAnimations, true)
            .environment(container)
            .environment(container.layout)
            .environment(container.popover)
            .environment(container.dataStore)
            .environment(container.renaming)
            .environment(\.colorScheme, .light)
        let (_, host) = show(view, in: .titled, size: CGSize(width: PanelMetrics.width, height: 300))

        let first = try XCTUnwrap(accounts.first)
        try await waitUntil { frames.byID[first] != nil }
        let top = try XCTUnwrap(frames.byID[first]).minY
        let scroller = try XCTUnwrap(scrollViews(in: host).first)
        scroller.contentView.scroll(to: NSPoint(x: 0, y: 120))
        scroller.reflectScrolledClipView(scroller.contentView)
        try await waitUntil { frames.byID[first].map { $0.minY < top - 50 } == true }

        container.popover.dashboardTab = .models
        try await waitUntil { frames.byID[first] == nil }
        container.popover.dashboardTab = .usage
        try await waitUntil { frames.byID[first].map { abs($0.minY - top) < 1 } == true }
    }

    func testFirstAccountCanBeAddedFromTheEmptyUsageTab() async throws {
        let defaults = isolatedDefaults()
        let registry = WidgetRegistry(providers: [], descriptors: [])
        let popover = PopoverState()
        popover.dashboardTab = .usage
        let view = DashboardContentView(reorderSpaceName: "reorder", reorderLift: .constant(nil), scrollPosition: .constant(ScrollPosition(edge: .top)))
            .environment(LayoutStore(registry: registry, defaults: defaults))
            .environment(popover)
        let (window, host) = show(view, in: .titled, size: CGSize(width: PanelMetrics.width, height: 300))
        if #available(macOS 26, *) {
            // The call to action is the last control, just above the empty view's bottom padding.
            let empty = EmptyDashboardView {}.frame(width: PanelMetrics.width - 2 * PanelMetrics.margin)
            let height = NSHostingView(rootView: empty).fittingSize.height
            click(CGPoint(x: host.bounds.midX, y: DashboardContentView.barGap + height - 26 - 14), window, host)
        } else {
            // An AppKit button tracks mouse-down in a modal loop on macOS 15.
            let button = try XCTUnwrap(firstButton(in: host))
            button.performClick(nil)
        }
        try await waitUntil { popover.isAddingAccount }
    }

    /// The Models and Sessions tabs and the Cost card read only local history, so they need no account.
    func testLocalHistoryViewsRenderWithoutAnyAccount() async throws {
        NSApplication.shared.setValue(true, forKey: "accessibilityEnhancedUserInterface")
        defer { NSApplication.shared.setValue(false, forKey: "accessibilityEnhancedUserInterface") }
        let defaults = isolatedDefaults()
        let registry = WidgetRegistry(providers: [], descriptors: [])
        let history = UsageHistoryStore(collector: EmptyUsageCollector())
        let emptyTitles = ["Add an Account", "Welcome Back"]
        func render(_ tab: DashboardTab) -> (window: NSWindow, host: NSView) {
            let popover = PopoverState()
            popover.dashboardTab = tab
            let view = DashboardContentView(reorderSpaceName: "reorder", reorderLift: .constant(nil), scrollPosition: .constant(ScrollPosition(edge: .top)))
                .defaultAppStorage(defaults)
                .environment(LayoutStore(registry: registry, defaults: defaults))
                .environment(popover)
                .environment(history)
            return show(view, in: .titled, size: CGSize(width: PanelMetrics.width, height: 600))
        }

        let models = render(.models)
        try await waitUntil { staticTexts(in: models.host).contains("No usage in this period") }
        XCTAssertTrue(staticTexts(in: models.host).contains("0 / day"), "\(staticTexts(in: models.host))")
        XCTAssertFalse(staticTexts(in: models.host).contains(where: emptyTitles.contains))
        models.window.close()

        let sessions = render(.sessions)
        try await waitUntil { staticTexts(in: sessions.host).contains("No sessions on this Mac yet.") }
        XCTAssertFalse(staticTexts(in: sessions.host).contains(where: emptyTitles.contains))
        sessions.window.close()

        let usage = render(.usage)
        defer { usage.window.close() }
        try await waitUntil { staticTexts(in: usage.host).contains(CostMetric.cost.emptyMessage) }
        let texts = staticTexts(in: usage.host)
        let cost = try XCTUnwrap(texts.firstIndex(of: CostMetric.cost.emptyMessage), "\(texts)")
        let empty = try XCTUnwrap(texts.firstIndex(where: emptyTitles.contains), "\(texts)")
        XCTAssertLessThan(cost, empty, "the Cost card sits above the empty state: \(texts)")
    }

    func testCostCardIsLeftOutWhenTurnedOff() async throws {
        NSApplication.shared.setValue(true, forKey: "accessibilityEnhancedUserInterface")
        defer { NSApplication.shared.setValue(false, forKey: "accessibilityEnhancedUserInterface") }
        let defaults = isolatedDefaults()
        defaults.set(false, forKey: CostSetting.visibleKey)
        let popover = PopoverState()
        popover.dashboardTab = .usage
        let view = DashboardContentView(reorderSpaceName: "reorder", reorderLift: .constant(nil), scrollPosition: .constant(ScrollPosition(edge: .top)))
            .defaultAppStorage(defaults)
            .environment(LayoutStore(registry: WidgetRegistry(providers: [], descriptors: []), defaults: defaults))
            .environment(popover)
            .environment(UsageHistoryStore(collector: EmptyUsageCollector()))
        let (window, host) = show(view, in: .titled, size: CGSize(width: PanelMetrics.width, height: 600))
        defer { window.close() }
        try await waitUntil { staticTexts(in: host).contains(where: ["Add an Account", "Welcome Back"].contains) }
        XCTAssertFalse(staticTexts(in: host).contains(CostMetric.cost.emptyMessage))
    }

    private func staticTexts(in element: Any) -> [String] {
        guard let node = element as? NSObject else { return [] }
        let text = node.value(forKey: "accessibilityRole") as? String == NSAccessibility.Role.staticText.rawValue
            ? (node.value(forKey: "accessibilityValue") as? String ?? node.value(forKey: "accessibilityLabel") as? String) : nil
        return [text].compactMap { $0 } + (node.value(forKey: "accessibilityChildren") as? [Any] ?? []).flatMap(staticTexts)
    }

    /// A skeleton takes the space of the rows that replace it, so nothing around it moves when a reading lands.
    func testSkeletonRowsAreTheHeightOfTheRowsThatReplaceThem() {
        let chatGPT = Provider(id: "codex@1", kind: .codex, accountLabel: "robin@example.com")
        func height(_ view: some View, width: CGFloat) -> CGFloat {
            NSHostingView(rootView: view.frame(width: width).environment(\.colorScheme, .light)).fittingSize.height
        }
        let lines = ["Session", "Weekly"].map { title in
            let data = WidgetData(title: title, kind: .percent, used: 40, limit: 100)
            return DashboardLine(descriptor: WidgetDescriptor(provider: chatGPT, key: title, metricLabel: title, sample: data), data: data)
        }
        let rowWidth = PanelMetrics.width - 2 * PanelMetrics.margin - 2 * DashboardGrid.cardPadding
        let waiting = DashboardAccountRows(account: DashboardAccount(provider: chatGPT, lines: [], waitingMetricIDs: lines.map(\.id)))
        let read = DashboardAccountRows(account: DashboardAccount(provider: chatGPT, lines: lines))
        XCTAssertEqual(height(waiting, width: rowWidth), height(read, width: rowWidth))
        XCTAssertGreaterThan(height(waiting, width: rowWidth), 2 * DashboardGrid.rowHeight - 1)
    }

    private func firstButton(in view: NSView) -> NSButton? {
        if let button = view as? NSButton { return button }
        for child in view.subviews {
            if let button = firstButton(in: child) { return button }
        }
        return nil
    }
}

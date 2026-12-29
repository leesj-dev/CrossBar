import AppKit
import SwiftUI
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class SettingsLayoutTests: QuietWindowTestCase {
    func testSettingsTabsDoNotScrollHorizontally() async throws {
        for tab in SettingsTab.allCases {
            try await assertNoHorizontalScroll(tab: tab)
        }
    }

    private func assertNoHorizontalScroll(tab: SettingsTab, line: UInt = #line) async throws {
        let defaults = isolatedDefaults()
        let accounts = AccountStore.forTesting(defaults: defaults)
        let container = AppContainer.forTesting(accounts: accounts, defaults: defaults)
        container.popover.screen = .settings
        container.popover.settingsTab = tab
        let settings = SettingsScreen()
            .defaultAppStorage(defaults)
            .environment(container)
            .environment(container.layout)
            .environment(container.popover)
            .environment(container.limitsStore)
        let (window, host) = show(settings, size: CGSize(width: PanelMetrics.width, height: 600))
        defer { window.close() }

        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()

        let scroller = try XCTUnwrap(scrollViews(in: host).first, "tab \(tab) has no scrollView")
        let clipBounds = scroller.contentView.bounds
        let docFrame = scroller.documentView?.frame ?? .zero
        let minX = scroller.contentView.constrainBoundsRect(NSRect(x: -1000, y: clipBounds.minY, width: clipBounds.width, height: clipBounds.height)).minX
        let maxX = scroller.contentView.constrainBoundsRect(NSRect(x: 1000, y: clipBounds.minY, width: clipBounds.width, height: clipBounds.height)).minX

        XCTAssertEqual(
            minX,
            maxX,
            accuracy: 0.5,
            "tab \(tab) scrolls horizontally: minX=\(minX), maxX=\(maxX), docFrame=\(docFrame), clipBounds=\(clipBounds)",
            line: line
        )
    }
}

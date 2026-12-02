import AppKit
import SwiftUI
import XCTest
@testable import CrossBarKit

@MainActor
final class SettingsLayoutTests: QuietWindowTestCase {
    func testSettingsTabsDoNotScrollHorizontally() async throws {
        for tab in SettingsTab.allCases {
            try await assertNoHorizontalScroll(tab: tab)
        }
    }

    func testSettingsInPopoverKeepsPanelBarsAndHasNoHorizontalScroll() async throws {
        let hosted = try await hostPopover(accounts: ["Personal"])
        hosted.open()
        hosted.popover.screen = .settings
        hosted.popover.settingsTab = .general

        try await waitUntil {
            guard let scroller = scrollViews(in: hosted.host).first else { return false }
            return scroller.contentInsets.top > 0 && scroller.contentInsets.bottom > 0
        }

        let scroller = try XCTUnwrap(scrollViews(in: hosted.host).first)
        let clipBounds = scroller.contentView.bounds
        let minX = scroller.contentView.constrainBoundsRect(NSRect(x: -1000, y: clipBounds.minY, width: clipBounds.width, height: clipBounds.height)).minX
        let maxX = scroller.contentView.constrainBoundsRect(NSRect(x: 1000, y: clipBounds.minY, width: clipBounds.width, height: clipBounds.height)).minX

        XCTAssertEqual(minX, maxX, accuracy: 0.5, "Settings in popover scrolls horizontally: minX=\(minX), maxX=\(maxX)")
        XCTAssertGreaterThan(scroller.contentInsets.top, 0, "top bar safe area inset should apply to Settings Form")
        XCTAssertGreaterThan(scroller.contentInsets.bottom, 0, "bottom bar safe area inset should apply to Settings Form")

        let scrollerInHost = hosted.host.convert(scroller.bounds, from: scroller)
        XCTAssertEqual(scrollerInHost.midX, hosted.host.bounds.midX, accuracy: 0.5, "Settings Form should stay centered in the panel")
    }

    private func assertNoHorizontalScroll(tab: SettingsTab, line: UInt = #line) async throws {
        let defaults = isolatedDefaults()
        let accounts = AccountStore(defaults: defaults, vault: InMemoryCredentialVault())
        let container = AppContainer.forTesting(accounts: accounts, defaults: defaults)
        container.popover.screen = .settings
        container.popover.settingsTab = tab
        let settings = SettingsScreen()
            .defaultAppStorage(defaults)
            .environment(container)
            .environment(container.layout)
            .environment(container.popover)
            .environment(container.dataStore)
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

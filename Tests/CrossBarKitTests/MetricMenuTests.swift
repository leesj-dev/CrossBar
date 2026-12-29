import AppKit
import SwiftUI
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class MetricMenuTests: QuietWindowTestCase {
    private final class Frames {
        var byID: [String: CGRect] = [:]
    }

    private struct Hosted {
        let window: NSWindow
        let host: NSView
        let layout: LayoutStore
        let frames: Frames
        let account: String
        let session: String
        let weekly: String
    }

    /// One Claude account with Session at 10% and Weekly used up.
    private func hostDashboard(tab: DashboardTab) async throws -> Hosted {
        let defaults = isolatedDefaults()
        let store = AccountStore.forTesting(defaults: defaults)
        let account = await store.added(kind: .claude, label: "Personal", credential: .oauth(.init(accessToken: "key"))).cardID
        let container = AppContainer.forTesting(accounts: store, defaults: defaults)
        container.popover.dashboardTab = tab
        container.limitsStore.snapshots[account] = AccountSnapshot(
            cardID: account, displayName: "Claude", plan: "Ultra",
            lines: [
                .progress(label: "Session", used: 10, limit: 100, format: .percent),
                .progress(label: "Weekly", used: 100, limit: 100, format: .percent)
            ]
        )
        let metrics = try XCTUnwrap(container.layout.displayGroups.first { $0.id == account }).metrics
        let frames = Frames()
        let view = DashboardView()
            .defaultAppStorage(defaults)
            .onPreferenceChange(ReorderFramePreferenceKey.self) { frames.byID = $0 }
            .environment(\.reduceAnimations, true)
            .environment(container)
            .environment(container.layout)
            .environment(container.popover)
            .environment(container.limitsStore)
            .environment(container.renaming)
            .environment(\.colorScheme, .light)
        let (window, host) = show(view, in: .titled, size: CGSize(width: PanelMetrics.width, height: 400))
        return Hosted(
            window: window, host: host, layout: container.layout, frames: frames, account: account,
            session: try XCTUnwrap(metrics.first { $0.title == "Session" }).id,
            weekly: try XCTUnwrap(metrics.first { $0.title == "Weekly" }).id
        )
    }

    /// The titles of the menu a right-click at `point` opens, separators as "", after choosing `title` in it.
    private func contextMenu(at point: CGPoint, in hosted: Hosted, choosing title: String? = nil) -> [String] {
        nonisolated(unsafe) var titles: [String] = []
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            nonisolated(unsafe) let object = note.object
            MainActor.assumeIsolated {
                guard let menu = object as? NSMenu else { return }
                titles = menu.items.map { $0.isSeparatorItem ? "" : $0.title }
                nonisolated(unsafe) let tracked = menu
                RunLoop.main.perform(inModes: [.eventTracking]) {
                    MainActor.assumeIsolated {
                        if let title, let index = titles.firstIndex(of: title) { tracked.performActionForItem(at: index) }
                        tracked.cancelTracking()
                    }
                }
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        for type in [NSEvent.EventType.rightMouseDown, .rightMouseUp] {
            hosted.window.sendEvent(NSEvent.mouseEvent(
                with: type,
                location: NSPoint(x: point.x, y: hosted.host.bounds.height - point.y),
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: hosted.window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: type == .rightMouseDown ? 1 : 0
            )!)
        }
        return titles
    }

    private let accountMenu = ["Refresh", "Rename", "Edit Account…"]

    func testRightClickingAMetricOnACardOffersHideAndTheAccountNameDoesNot() async throws {
        try QuietTestProcess.requireFocus()
        let hosted = try await hostDashboard(tab: .usage)
        try await waitUntil { [hosted.account, hosted.session, hosted.weekly].allSatisfy { hosted.frames.byID[$0] != nil } }
        let session = try XCTUnwrap(hosted.frames.byID[hosted.session])

        XCTAssertEqual(contextMenu(at: CGPoint(x: session.midX, y: session.midY), in: hosted), ["Hide", ""] + accountMenu)

        let account = try XCTUnwrap(hosted.frames.byID[hosted.account])
        let name = CGPoint(x: account.midX, y: (account.minY + session.minY) / 2)
        XCTAssertEqual(contextMenu(at: name, in: hosted), accountMenu, "the account's name has no metric to hide")
    }

    func testHideInAMetricsMenuOnACardTurnsItOffAndItsRowLeaves() async throws {
        try QuietTestProcess.requireFocus()
        let hosted = try await hostDashboard(tab: .usage)
        try await waitUntil { [hosted.session, hosted.weekly].allSatisfy { hosted.frames.byID[$0] != nil } }
        let session = try XCTUnwrap(hosted.frames.byID[hosted.session])

        XCTAssertEqual(contextMenu(at: CGPoint(x: session.midX, y: session.midY), in: hosted, choosing: "Hide"),
                       ["Hide", ""] + accountMenu)
        XCTAssertFalse(hosted.layout.isMetricShown(hosted.session), "its switch on the account page reads off")
        try await waitUntil { hosted.frames.byID[hosted.session] == nil }
        XCTAssertNotNil(hosted.frames.byID[hosted.weekly])
    }
}

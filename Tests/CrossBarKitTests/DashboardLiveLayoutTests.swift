import AppKit
import SwiftUI
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class DashboardLiveLayoutTests: QuietWindowTestCase {
    /// The reset popover covers the amounts, so a click meant for it used to flip Show Usage As.
    func testAClickMeantForAResetPopoverDoesNotFlipTheAmountUnderIt() async throws {
        defer { HoverPopoverState.dismissAll() }
        let defaults = isolatedDefaults()
        let accounts = AccountStore.forTesting(defaults: defaults)
        let account = await accounts.added(kind: .claude, label: "Personal", credential: .oauth(.init(accessToken: "unused")))
        let container = AppContainer.forTesting(accounts: accounts, defaults: defaults)
        container.limitsStore.snapshots[account.cardID] = AccountSnapshot(
            cardID: account.cardID, displayName: "Claude", lines: [.percent("Weekly", 30)]
        )
        let (window, host, frames) = hostList(container)
        let rowID = "\(account.cardID).weekly"
        try await waitUntil { frames.byID[rowID] != nil }
        let row = try XCTUnwrap(frames.byID[rowID])
        let amount = CGPoint(x: row.maxX - DashboardGrid.resetWidth - DashboardGrid.columnGap - 10, y: row.midY)
        let overAmount = window.convertPoint(toScreen: NSPoint(x: amount.x, y: host.bounds.height - amount.y))
        func claimedPopover(resetAt press: NSPoint) -> HoverPopoverState {
            let popover = HoverPopoverState()
            popover.openDetails()
            popover.setPinned(true)
            popover.resetPressed(at: press)
            popover.setPinned(false)
            return popover
        }

        let open = claimedPopover(resetAt: overAmount)
        click(amount, window, host)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(open.isPresented, "The click didn't dismiss the popover")
        XCTAssertEqual(container.display.meterStyle, .remaining, "The click that dismissed the popover went through it")

        // Spending the last reset removes its row, which closes the popover under the pointer.
        claimedPopover(resetAt: overAmount).dismiss()
        try await Task.sleep(for: .milliseconds(600))
        click(amount, window, host)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(container.display.meterStyle, .remaining, "The click landed where the popover had just been")

        // Moving to an amount and clicking it still flips it.
        claimedPopover(resetAt: NSPoint(x: overAmount.x, y: overAmount.y + 40)).dismiss()
        try await Task.sleep(for: .milliseconds(600))
        click(amount, window, host)
        try await waitUntil { container.display.meterStyle == .used }
    }

    private final class Frames {
        var byID: [String: CGRect] = [:]
    }

    private func hostList(_ container: AppContainer) -> (window: NSWindow, host: NSView, frames: Frames) {
        let frames = Frames()
        let view = DashboardList(reorderSpaceName: "test", reorderLift: .constant(nil))
            .coordinateSpace(name: "test")
            .onPreferenceChange(ReorderFramePreferenceKey.self) { frames.byID = $0 }
            .frame(width: PanelMetrics.width - 2 * PanelMetrics.margin)
            .environment(container)
            .environment(container.layout)
            .environment(container.limitsStore)
            .environment(container.renaming)
            .environment(container.popover)
            .environment(\.colorScheme, .light)
        let (window, host) = show(view)
        return (window, host, frames)
    }

    func testDefaultNamedSiblingAccountsCanBeReorderedByTheirCaptions() async throws {
        let defaults = isolatedDefaults()
        let accounts = AccountStore.forTesting(defaults: defaults)
        let personal = await accounts.added(kind: .claude, label: "Claude", credential: .oauth(.init(accessToken: "first")))
        let work = await accounts.added(kind: .claude, label: "Work", credential: .oauth(.init(accessToken: "second")))
        let container = AppContainer.forTesting(accounts: accounts, defaults: defaults)
        for account in [personal, work] {
            container.limitsStore.snapshots[account.cardID] = AccountSnapshot(
                cardID: account.cardID, displayName: "Claude", lines: [.percent("Weekly", 30)]
            )
        }
        let (window, host, frames) = hostList(container)
        let firstRowID = "\(personal.cardID).weekly"
        try await waitUntil { frames.byID[firstRowID] != nil && frames.byID[work.cardID] != nil }
        let first = try XCTUnwrap(frames.byID[personal.cardID])
        let row = try XCTUnwrap(frames.byID[firstRowID])
        let target = try XCTUnwrap(frames.byID[work.cardID])
        XCTAssertGreaterThan(row.minY, first.minY, "There is no caption to drag")
        let start = CGPoint(x: first.minX + 10, y: (first.minY + row.minY) / 2)
        let end = CGPoint(x: target.minX + 10, y: target.midY)
        send(.leftMouseDown, at: start, window, host)
        send(.leftMouseDragged, at: CGPoint(x: start.x + 6, y: start.y), window, host)
        send(.leftMouseDragged, at: end, window, host)
        send(.leftMouseUp, at: end, window, host)
        try await waitUntil { container.layout.orderedCardIDs() == [work.cardID, personal.cardID] }
        XCTAssertNil(container.renaming.edit)
    }
}

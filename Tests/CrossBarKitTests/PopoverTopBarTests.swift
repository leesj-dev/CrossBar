import AppKit
import SwiftUI
import XCTest
@testable import CrossBarKit

@MainActor
final class PopoverTopBarTests: QuietWindowTestCase {
    func testTheAddNewAccountButtonOpensAddAccount() async throws {
        let defaults = isolatedDefaults()
        let container = AppContainer.forTesting(
            accounts: AccountStore(defaults: defaults, vault: InMemoryCredentialVault()),
            defaults: defaults
        )
        let popover = container.popover

        popover.openAccounts(nil)
        let view = DashboardView()
            .environment(\.reduceAnimations, true)
            .environment(container)
            .environment(container.layout)
            .environment(popover)
            .environment(container.dataStore)
            .environment(container.renaming)
        let (window, host) = show(view, in: .titled, size: CGSize(width: PanelMetrics.width, height: 400))
        XCTAssertNil(window.attachedSheet)

        readsAccessibility()
        try await waitUntil { accessibleButton("Add New Account", in: host) != nil }
        pressAccessibly(try XCTUnwrap(accessibleButton("Add New Account", in: host)))
        try await waitUntil { window.attachedSheet != nil }

        XCTAssertTrue(popover.isAddingAccount)
        let sheet = try XCTUnwrap(window.attachedSheet, "the button didn't present the Add Account sheet")
        XCTAssertFalse(QuietTestProcess.onAScreen(sheet), "the sheet shows on a screen")
    }
}

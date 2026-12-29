import Foundation
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class AccountChangeTests: XCTestCase {
    func testAccountChangesUpdateTheDashboardInPlace() async throws {
        let defaults = isolatedDefaults()
        let accounts = AccountStore.forTesting(defaults: defaults)
        let container = AppContainer.forTesting(accounts: accounts, defaults: defaults)
        let layout = container.layout
        let limitsStore = container.limitsStore
        XCTAssertTrue(layout.displayGroups.isEmpty)

        let codex = await accounts.added(kind: .codex, label: "Work", credential: .oauth(.init(accessToken: "key")))
        try await waitUntil { layout.displayGroups.map(\.card.id) == [codex.cardID] }
        XCTAssertEqual(layout.displayGroups.first?.card.accountLabel, "Work")

        let claude = await accounts.added(kind: .claude, label: "Home", credential: .oauth(.init(accessToken: "key")))
        try await waitUntil { layout.displayGroups.count == 2 }
        XCTAssertEqual(Set(layout.displayGroups.map(\.card.id)), [codex.cardID, claude.cardID])

        accounts.rename(codex.id, to: "Personal")
        try await waitUntil {
            layout.displayGroups.first { $0.card.id == codex.cardID }?.card.accountLabel == "Personal"
        }

        try await accounts.remove(claude.id)
        try await waitUntil { layout.displayGroups.map(\.card.id) == [codex.cardID] }

        XCTAssertTrue(container.layout === layout)
        XCTAssertTrue(container.limitsStore === limitsStore)
    }
}

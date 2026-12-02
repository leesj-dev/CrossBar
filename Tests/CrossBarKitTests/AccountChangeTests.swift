import Foundation
import XCTest
@testable import CrossBarKit

@MainActor
final class AccountChangeTests: XCTestCase {
    func testAccountChangesUpdateTheDashboardInPlace() async throws {
        let defaults = isolatedDefaults()
        let accounts = AccountStore(defaults: defaults, vault: InMemoryCredentialVault())
        let container = AppContainer.forTesting(accounts: accounts, defaults: defaults)
        let layout = container.layout
        let dataStore = container.dataStore
        XCTAssertTrue(layout.displayGroups.isEmpty)

        let codex = accounts.add(kind: .codex, label: "Work", credential: .oauth(.init(accessToken: "key")))
        try await waitUntil { layout.displayGroups.map(\.provider.id) == [codex.cardID] }
        XCTAssertEqual(layout.displayGroups.first?.provider.accountLabel, "Work")

        let claude = accounts.add(kind: .claude, label: "Home", credential: .oauth(.init(accessToken: "key")))
        try await waitUntil { layout.displayGroups.count == 2 }
        XCTAssertEqual(Set(layout.displayGroups.map(\.provider.id)), [codex.cardID, claude.cardID])

        accounts.rename(codex.id, to: "Personal")
        try await waitUntil {
            layout.displayGroups.first { $0.provider.id == codex.cardID }?.provider.accountLabel == "Personal"
        }

        accounts.remove(claude.id)
        try await waitUntil { layout.displayGroups.map(\.provider.id) == [codex.cardID] }

        XCTAssertTrue(container.layout === layout)
        XCTAssertTrue(container.dataStore === dataStore)
    }
}

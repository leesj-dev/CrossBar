import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

final class AccountInitialsTests: XCTestCase {
    func testABadgeIsTheFirstLetterOfTheNameOrTheFirstTwoWhenAnotherAccountSharesIt() {
        XCTAssertEqual(AccountInitials.tags(for: ["Work", "personal"]), ["W", "P"])
        XCTAssertEqual(AccountInitials.tags(for: ["Work", "weekend", "Personal"]), ["WO", "WE", "P"])
        XCTAssertEqual(AccountInitials.tags(for: ["  side project", "alex@example.com"]), ["S", "A"])
        XCTAssertEqual(AccountInitials.tags(for: [""]), [""])
    }

    func testEveryAccountOfAProviderWithSeveralCarriesItsBadge() {
        let registry = CardRegistry(cards: [
            AccountCard(id: "claude@1", kind: .claude, accountLabel: "Personal"),
            AccountCard(id: "codex@1", kind: .codex, accountLabel: "alex@example.com"),
            AccountCard(id: "claude@2", kind: .claude, accountLabel: "Work"),
            AccountCard(id: "claude@3", kind: .claude, accountLabel: "Weekend")
        ], descriptors: [])

        XCTAssertEqual(registry.cards.map(\.badge), ["P", nil, "WO", "WE"])
    }

    @MainActor
    func testRenamingAnAccountChangesItsBadge() async throws {
        let defaults = isolatedDefaults()
        let accounts = AccountStore.forTesting(defaults: defaults)
        let personal = await accounts.added(kind: .claude, label: "Personal", credential: .oauth(.init(accessToken: "key")))
        _ = await accounts.added(kind: .claude, label: "Work", credential: .oauth(.init(accessToken: "key")))
        let container = AppContainer.forTesting(accounts: accounts, defaults: defaults, http: RoutingHTTPClient { _ in
            HTTPResponse(statusCode: 401, headers: [:], body: Data())
        })
        try await waitUntil { container.layout.card(id: personal.cardID)?.badge == "P" }

        accounts.rename(personal.id, to: "Weekend")

        try await waitUntil { container.layout.card(id: personal.cardID)?.badge == "WE" }
        XCTAssertEqual(container.layout.orderedCards().map(\.badge), ["WE", "WO"])
    }
}

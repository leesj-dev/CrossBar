import XCTest
@testable import CrossBarKit

final class AccountInitialsTests: XCTestCase {
    func testABadgeIsTheFirstLetterOfTheNameOrTheFirstTwoWhenAnotherAccountSharesIt() {
        XCTAssertEqual(AccountInitials.tags(for: ["Work", "personal"]), ["W", "P"])
        XCTAssertEqual(AccountInitials.tags(for: ["Work", "weekend", "Personal"]), ["WO", "WE", "P"])
        XCTAssertEqual(AccountInitials.tags(for: ["  side project", "alex@example.com"]), ["S", "A"])
        XCTAssertEqual(AccountInitials.tags(for: [""]), [""])
    }

    func testEveryAccountOfAProviderWithSeveralCarriesItsBadge() {
        let registry = WidgetRegistry(providers: [
            Provider(id: "claude@1", kind: .claude, accountLabel: "Personal"),
            Provider(id: "codex@1", kind: .codex, accountLabel: "alex@example.com"),
            Provider(id: "claude@2", kind: .claude, accountLabel: "Work"),
            Provider(id: "claude@3", kind: .claude, accountLabel: "Weekend"),
        ], descriptors: [])

        XCTAssertEqual(registry.providers.map(\.badge), ["P", nil, "WO", "WE"])
    }

    @MainActor
    func testRenamingAnAccountChangesItsBadge() async throws {
        let defaults = isolatedDefaults()
        let accounts = AccountStore(defaults: defaults, vault: InMemoryCredentialVault())
        let personal = accounts.add(kind: .claude, label: "Personal", credential: .oauth(.init(accessToken: "key")))
        _ = accounts.add(kind: .claude, label: "Work", credential: .oauth(.init(accessToken: "key")))
        let container = AppContainer.forTesting(accounts: accounts, defaults: defaults, http: RoutingHTTPClient { _ in
            HTTPResponse(statusCode: 401, headers: [:], body: Data())
        })
        try await waitUntil { container.layout.provider(id: personal.cardID)?.badge == "P" }

        accounts.rename(personal.id, to: "Weekend")

        try await waitUntil { container.layout.provider(id: personal.cardID)?.badge == "WE" }
        XCTAssertEqual(container.layout.orderedProviders().map(\.badge), ["WE", "WO"])
    }
}

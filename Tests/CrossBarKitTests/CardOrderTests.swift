import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class CardOrderTests: XCTestCase {
    func testNewProvidersGoToTheBottomInTheOrderTheyWereAdded() async throws {
        let app = makeApp()
        await app.add(.codex)
        await app.add(.claude)

        let expected = ["codex", "claude"]
        XCTAssertEqual(app.accountsScreenFamilies, expected)
        XCTAssertEqual(app.dashboardFamilies, expected)
    }

    func testNewAccountGoesToTheBottomOfItsProvider() async throws {
        let app = makeApp()
        let firstClaude = await app.add(.claude)
        let codex = await app.add(.codex)
        XCTAssertTrue(app.layout.reorderFamily(dragged: "codex", target: "claude"))

        let secondClaude = await app.add(.claude)

        XCTAssertEqual(
            app.accountsScreen,
            [codex.cardID, firstClaude.cardID, secondClaude.cardID]
        )
        XCTAssertEqual(app.dashboard, [
            ["codex": [codex.cardID]],
            ["claude": [firstClaude.cardID, secondClaude.cardID]]
        ])
    }

    func testASecondAccountJoinsItsProviderWithoutADrag() async throws {
        let app = makeApp()
        let firstClaude = await app.add(.claude)
        let codex = await app.add(.codex)
        let secondClaude = await app.add(.claude)

        let accounts = [firstClaude.cardID, secondClaude.cardID, codex.cardID]
        let dashboard = [["claude": [firstClaude.cardID, secondClaude.cardID]], ["codex": [codex.cardID]]]
        XCTAssertEqual(app.accountsScreen, accounts)
        XCTAssertEqual(app.dashboard, dashboard)

        app.relaunch()

        XCTAssertEqual(app.accountsScreen, accounts)
        XCTAssertEqual(app.dashboard, dashboard)
    }

    func testAnAccountKeepsItsPlaceWhenItsProvidersFirstAccountIsRemoved() async throws {
        let app = makeApp()
        let firstClaude = await app.add(.claude)
        let codex = await app.add(.codex)
        let secondClaude = await app.add(.claude)

        try await app.remove(firstClaude)

        XCTAssertEqual(app.accountsScreen, [secondClaude.cardID, codex.cardID])
        XCTAssertEqual(app.dashboard, [["claude": [secondClaude.cardID]], ["codex": [codex.cardID]]])
    }

    func testAccountsStayGroupedByProviderWhenDragged() async throws {
        let app = makeApp()
        let firstClaude = await app.add(.claude)
        let codex = await app.add(.codex)
        let secondClaude = await app.add(.claude)

        XCTAssertFalse(app.layout.reorderCard(dragged: codex.cardID, target: secondClaude.cardID))
        XCTAssertEqual(app.accountsScreen, [firstClaude.cardID, secondClaude.cardID, codex.cardID])

        XCTAssertTrue(app.layout.reorderCard(dragged: secondClaude.cardID, target: firstClaude.cardID))
        XCTAssertEqual(app.accountsScreen, [secondClaude.cardID, firstClaude.cardID, codex.cardID])
        XCTAssertEqual(app.dashboard, [["claude": [secondClaude.cardID, firstClaude.cardID]], ["codex": [codex.cardID]]])
    }

    func testProviderRemovedAndAddedBackGoesToTheBottom() async throws {
        let app = makeApp()
        let claude = await app.add(.claude)
        await app.add(.codex)

        try await app.remove(claude)
        await app.add(.claude)

        XCTAssertEqual(app.accountsScreenFamilies, ["codex", "claude"])
        XCTAssertEqual(app.dashboardFamilies, ["codex", "claude"])
    }

    func testSavedOrderAndNewProvidersSurviveRelaunch() async throws {
        let app = makeApp()
        await app.add(.claude)
        await app.add(.codex)
        XCTAssertTrue(app.layout.reorderFamily(dragged: "codex", target: "claude"))

        app.relaunch()

        let expected = ["codex", "claude"]
        XCTAssertEqual(app.accountsScreenFamilies, expected)
        XCTAssertEqual(app.dashboardFamilies, expected)
    }

    private func makeApp() -> OrderingApp {
        let defaults = isolatedDefaults()
        return OrderingApp(defaults: defaults)
    }
}

@MainActor
private final class OrderingApp {
    private let defaults: UserDefaults
    private let vault = InMemoryCredentialVault()
    private(set) var accounts: AccountStore
    private(set) var layout: LayoutStore

    init(defaults: UserDefaults) {
        self.defaults = defaults
        accounts = AccountStore.forTesting(defaults: defaults, vault: vault)
        layout = LayoutStore(registry: Self.registry(accounts), defaults: defaults)
    }

    @discardableResult
    func add(_ kind: ProviderKind) async -> Account {
        let account = await accounts.added(kind: kind, label: kind.displayName, credential: .oauth(.init(accessToken: "key")))
        layout.apply(registry: Self.registry(accounts))
        return account
    }

    func remove(_ account: Account) async throws {
        try await accounts.remove(account.id)
        layout.apply(registry: Self.registry(accounts))
    }

    func relaunch() {
        accounts = AccountStore.forTesting(defaults: defaults, vault: vault)
        layout = LayoutStore(registry: Self.registry(accounts), defaults: defaults)
    }

    var accountsScreen: [String] { layout.orderedCards().map(\.id) }

    var accountsScreenFamilies: [String] {
        var families: [String] = []
        for id in layout.orderedCards().map(\.kind.rawValue) where !families.contains(id) {
            families.append(id)
        }
        return families
    }

    var dashboard: [[String: [String]]] {
        DashboardFamily.make(groups: layout.displayGroups) { DashboardLine(descriptor: $0, data: $0.sample) }
            .map { [$0.id: $0.accounts.map(\.id)] }
    }

    var dashboardFamilies: [String] { dashboard.flatMap(\.keys) }

    private static func registry(_ accounts: AccountStore) -> CardRegistry {
        CardRegistry(accounts: accounts.accounts)
    }
}

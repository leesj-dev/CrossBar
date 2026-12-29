import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class DashboardMenusTests: XCTestCase {
    private let claude = AccountCard(id: "claude@1", kind: .claude, accountLabel: "Personal")
    private let claudeLinks: [DashboardCommand?] = ProviderKind.claude.links.map { .open($0.url) }

    private func commands(_ sections: DashboardMenus.Sections) -> [[DashboardCommand?]] {
        sections.map { $0.map(\.command) }
    }

    private var account: DashboardAccount { DashboardAccount(card: claude, lines: []) }

    func testTheProviderMenuRefreshesManagesEveryAccountAndOpensTheLinks() {
        let sole = DashboardMenus.provider(DashboardFamily(id: "claude", card: claude, accounts: [account]))
        XCTAssertEqual(commands(sole), [[.refresh(["claude@1"])], [.manageAccounts], claudeLinks],
                       "a one-account card's header has the provider's menu too")

        let other = AccountCard(id: "claude@2", kind: .claude, accountLabel: "AM 1")
        let family = DashboardFamily(id: "claude", card: claude, accounts: [account, DashboardAccount(card: other, lines: [])])

        XCTAssertEqual(commands(DashboardMenus.provider(family)), [
            [.refresh(["claude@1", "claude@2"])],
            [.manageAccounts],
            claudeLinks
        ])
    }

    func testAMetricCanOnlyBeHidden() {
        XCTAssertEqual(DashboardMenus.metric("claude@1.weekly"), [
            DashboardMenuItem(title: "Hide", command: .hide("claude@1.weekly"), systemImage: "eye.slash")
        ])
    }

    func testTheAccountMenuKeepsItsActionsWhenShowingAStatus() {
        let menu = DashboardMenus.account(account, status: nil)
        XCTAssertEqual(commands(menu), [
            [.refresh(["claude@1"]), .rename("claude@1"), .editAccount("claude@1")]
        ])
        let message = "Couldn't refresh. Check your connection."
        XCTAssertEqual(DashboardMenus.account(account, status: message), [[DashboardMenuItem(title: message)]] + menu)
    }
}

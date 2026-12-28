import XCTest
@testable import CrossBarKit

@MainActor
final class DashboardMenusTests: XCTestCase {
    private let claude = Provider(id: "claude@1", kind: .claude, accountLabel: "Personal")
    private let claudeLinks: [DashboardCommand?] = ProviderKind.claude.links.map { .open($0.url) }

    private func commands(_ sections: DashboardMenus.Sections) -> [[DashboardCommand?]] {
        sections.map { $0.map(\.command) }
    }

    private var account: DashboardAccount { DashboardAccount(provider: claude, lines: []) }

    func testTheProviderMenuRefreshesManagesEveryAccountAndOpensTheLinks() {
        let sole = DashboardMenus.provider(DashboardFamily(id: "claude", provider: claude, accounts: [account]))
        XCTAssertEqual(commands(sole), [[.refresh(["claude@1"])], [.manageAccounts], claudeLinks],
                       "a one-account card's header has the provider's menu too")

        let other = Provider(id: "claude@2", kind: .claude, accountLabel: "AM 1")
        let family = DashboardFamily(id: "claude", provider: claude, accounts: [account, DashboardAccount(provider: other, lines: [])])

        XCTAssertEqual(commands(DashboardMenus.provider(family)), [
            [.refresh(["claude@1", "claude@2"])],
            [.manageAccounts],
            claudeLinks,
        ])
    }

    func testAMetricCanOnlyBeHidden() {
        XCTAssertEqual(DashboardMenus.metric("claude@1.weekly"), [
            DashboardMenuItem(title: "Hide", command: .hide("claude@1.weekly"), systemImage: "eye.slash"),
        ])
    }

    func testTheAccountMenuKeepsItsActionsWhenShowingAStatus() {
        let menu = DashboardMenus.account(account, status: nil)
        XCTAssertEqual(commands(menu), [
            [.refresh(["claude@1"]), .rename("claude@1"), .editAccount("claude@1")],
        ])
        let message = "Couldn't refresh. Check your connection."
        XCTAssertEqual(DashboardMenus.account(account, status: message), [[DashboardMenuItem(title: message)]] + menu)
    }
}

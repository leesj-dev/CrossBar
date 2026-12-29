import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

final class DashboardFamilyTests: XCTestCase {
    func testEveryMetricWithDataIsALineAndAccountsShareTheirProviderCard() {
        func provider(_ id: String) -> AccountCard {
            AccountCard(id: id, kind: .claude, accountLabel: id)
        }
        func data(_ title: String, hasData: Bool = true) -> MetricReading {
            var data = MetricReading(title: title, kind: .percent, used: 10, limit: 100)
            data.hasData = hasData
            return data
        }
        let samples = ["session": data("Session"), "fable": data("Fable"), "weekly": data("Weekly", hasData: false)]
        func descriptor(_ id: String) -> MetricDescriptor {
            MetricDescriptor(card: AccountCard(id: "claude", kind: .claude), key: id, metricLabel: samples[id]!.title, sample: samples[id]!)
        }
        let groups = [
            CardMetrics(card: provider("claude@1"), metrics: ["session", "fable", "weekly"].map(descriptor)),
            CardMetrics(card: provider("claude@2"), metrics: [descriptor("fable")])
        ]
        let families = DashboardFamily.make(groups: groups) { DashboardLine(descriptor: $0, data: $0.sample) }
        XCTAssertEqual(families.map(\.id), ["claude"])
        XCTAssertEqual(families[0].accounts.map { $0.lines.map(\.descriptor.key) }, [["session", "fable"], ["fable"]])
    }

    func testEachCaptionNamesItsAccount() {
        func family(_ accounts: [AccountCard]) -> DashboardFamily {
            DashboardFamily(id: "codex", card: accounts[0], accounts: accounts.map { DashboardAccount(card: $0, lines: []) })
        }
        func codex(_ label: String?) -> AccountCard {
            AccountCard(id: "codex@\(label ?? "plain")", kind: .codex, accountLabel: label)
        }
        XCTAssertEqual(family([codex("Lakeside")]).accounts.map(\.name), ["Lakeside"])
        XCTAssertEqual(family([codex("Lakeside"), codex("sam@example.com"), codex("Codex"), codex(nil)]).accounts.map(\.name),
                       ["Lakeside", "sam@example.com", "Codex", "ChatGPT"])
    }

    func testTheLimitResetsRowShowsOnlyWhileAResetIsAvailable() {
        func resets(_ count: Double) -> MetricReading {
            var data = MetricReading(title: "Rate Limit Resets", kind: .count, used: count, limit: nil)
            data.values = [MetricValue(number: count, kind: .count, label: "available")]
            data.showsResetExpiries = true
            return data
        }
        let weekly = MetricReading(title: "Weekly", kind: .percent, used: 10, limit: 100)
        func account(resetCount: Double) -> DashboardAccount {
            let samples = ["resets": resets(resetCount), "weekly": weekly]
            let group = CardMetrics(
                card: AccountCard(id: "codex@1", kind: .codex),
                metrics: ["resets", "weekly"].map {
                    MetricDescriptor(
                        card: AccountCard(id: "codex", kind: .codex), key: $0, metricLabel: samples[$0]!.title, sample: samples[$0]!)
                }
            )
            return DashboardFamily.make(groups: [group]) { DashboardLine(descriptor: $0, data: $0.sample) }[0].accounts[0]
        }
        XCTAssertEqual(account(resetCount: 2).lines.map(\.descriptor.key), ["resets", "weekly"])
        XCTAssertEqual(account(resetCount: 0).lines.map(\.descriptor.key), ["weekly"])
    }
}

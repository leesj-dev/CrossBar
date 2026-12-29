import CrossBarAccounts
import Foundation

struct CardMetrics: Identifiable {
    let card: AccountCard
    let metrics: [MetricDescriptor]
    var id: String { card.id }
}

struct DashboardFamily: Identifiable {
    let id: String
    let card: AccountCard
    var accounts: [DashboardAccount]

    var accountIDs: [String] { accounts.map(\.id) }
}

struct DashboardAccount: Identifiable {
    let card: AccountCard
    let lines: [DashboardLine]
    /// Before the account's first reading, the metrics it shows, each drawn as a skeleton row.
    var waitingMetricIDs: [String] = []

    var id: String { card.id }
    var name: String { card.accountName }
}

struct DashboardLine: Identifiable {
    let descriptor: MetricDescriptor
    let data: MetricReading
    var id: String { descriptor.id }

    /// Spent reset grants remain available to CLI clients.
    var isVisible: Bool {
        guard data.hasData else { return false }
        if data.showsResetExpiries { return data.resetCreditCount > 0 }
        return true
    }
}

extension DashboardFamily {
    static func make(
        groups: [CardMetrics], isWaiting: (AccountCard) -> Bool = { _ in false }, line: (MetricDescriptor) -> DashboardLine
    ) -> [DashboardFamily] {
        var families: [DashboardFamily] = []
        for group in groups {
            let account = isWaiting(group.card)
                ? DashboardAccount(card: group.card, lines: [], waitingMetricIDs: group.metrics.map(\.id))
                : DashboardAccount(card: group.card, lines: group.metrics.map(line).filter(\.isVisible))
            let familyID = group.card.kind.rawValue
            if let index = families.firstIndex(where: { $0.id == familyID }) {
                families[index].accounts.append(account)
            } else {
                families.append(DashboardFamily(id: familyID, card: group.card, accounts: [account]))
            }
        }
        return families
    }
}

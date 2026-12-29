import Foundation

enum CopilotMetrics {
    static func descriptors(for card: AccountCard) -> [MetricDescriptor] {
        if card.organization != nil {
            [
                .values(key: "orgCredits", card: card, title: "Org Credits")
                    .exportingLimit("orgCredits", unit: "credits", source: .value(kind: .count, label: "credits")),
                .values(key: "orgSpend", card: card, title: "Org Spend", valueWord: "spent")
                    .exportingLimit("orgSpend", unit: "usd", source: .value(kind: .dollars))
            ]
        } else {
            [
                .percent(key: "premium", card: card, title: "Credits", metricLabel: "Credits")
                    .exportingLimit("premiumCredits", unit: "credits", source: .progressOrValue(kind: .count)),
                .values(key: "extra", card: card, title: "Extra Usage")
                    .exportingLimit("extraUsage", unit: "count", source: .value(kind: .count)),
                .boundedCount(key: "chat", card: card, title: "Chat", limit: 0)
                    .exportingLimit("chat", unit: "percent"),
                .boundedCount(key: "completions", card: card, title: "Completions", limit: 0)
                    .exportingLimit("completions", unit: "percent")
            ]
        }
    }

    static let menuBarKeySets = [["premium"], ["orgCredits", "orgSpend"]]
}

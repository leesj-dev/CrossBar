import Foundation

enum CodexMetrics {
    static func descriptors(for card: AccountCard) -> [MetricDescriptor] {
        [
            .percent(key: "session", card: card, title: "Session")
                .exportingLimit("session", unit: "percent"),
            .percent(key: "weekly", card: card, title: "Weekly")
                .exportingLimit("weekly", unit: "percent"),
            .percent(key: "spark", card: card, title: "Spark")
                .exportingLimit("spark", unit: "percent"),
            .percent(key: "sparkWeekly", card: card, title: "Spark Weekly")
                .exportingLimit("sparkWeekly", unit: "percent"),
            .values(key: "credits", card: card, title: "Extra Usage", metricLabel: "Credits")
                .exportingLimit("credits", kind: .balance, unit: "credits", source: .value(kind: .count, label: "credits")),
            .boundedCount(key: "creditLimit", card: card, title: "Credit Limit", limit: 0),
            .rateLimitResets(card: card)
        ]
    }

    static let menuBarKeySets = [["session", "weekly"]]
}

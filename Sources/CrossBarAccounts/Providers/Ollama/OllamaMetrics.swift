import Foundation

enum OllamaMetrics {
    static func descriptors(for card: AccountCard) -> [MetricDescriptor] {
        [
            .percent(key: "session", card: card, title: "Session")
                .exportingLimit("session", unit: "percent"),
            .percent(key: "weekly", card: card, title: "Weekly")
                .exportingLimit("weekly", unit: "percent"),
            .percent(key: "monthly", card: card, title: "Monthly")
                .exportingLimit("monthly", unit: "percent"),
            .values(key: "purchasedCredits", card: card, title: "Extra Usage", metricLabel: "Purchased Credits", valueWord: "left")
                .exportingLimit("purchasedCredits", kind: .balance, unit: "usd", source: .value(kind: .dollars))
        ]
    }

    static let menuBarKeySets = [["session", "weekly"]]
}

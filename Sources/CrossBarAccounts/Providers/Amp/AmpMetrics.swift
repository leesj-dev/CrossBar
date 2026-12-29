import Foundation

enum AmpMetrics {
    static func descriptors(for card: AccountCard) -> [MetricDescriptor] {
        [
            .boundedDollars(key: "agent", card: card, title: "Agent Usage", limit: 20)
                .exportingLimit("agentUsage", unit: "usd"),
            .boundedCount(key: "orbHours", card: card, title: "Orb Hours", limit: 750)
                .exportingLimit("orbHours", unit: "hours"),
            .percent(key: "free", card: card, title: "Amp Free")
                .exportingLimit("free", unit: "percent"),
            .values(key: "credits", card: card, title: "Credits", metricLabel: "Individual Credits", valueWord: "left")
                .exportingLimit("credits", kind: .balance, unit: "usd", source: .value(kind: .dollars))
        ]
    }

    static let menuBarKeySets = [["agent", "free"], ["credits"]]
}

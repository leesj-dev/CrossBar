import Foundation

enum VercelMetrics {
    static func descriptors(for card: AccountCard) -> [MetricDescriptor] {
        [
            .percent(key: "session", card: card, title: "Session", sessionStartSignal: .missingResetDate)
                .exportingLimit("session", unit: "percent"),
            .percent(key: "monthly", card: card, title: "Monthly")
                .exportingLimit("monthly", unit: "percent"),
            .values(key: "credits", card: card, title: "Extra Usage", metricLabel: "AI Gateway Credits", valueWord: "left")
                .exportingLimit("credits", kind: .balance, unit: "usd", source: .value(kind: .dollars))
        ]
    }

    static let menuBarKeySets = [["session", "monthly"]]
}

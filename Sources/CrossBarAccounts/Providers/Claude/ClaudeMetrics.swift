import Foundation

enum ClaudeMetrics {
    static func descriptors(for card: AccountCard) -> [MetricDescriptor] {
        [
            .percent(key: "session", card: card, title: "Session", sessionStartSignal: .missingResetDate)
                .exportingLimit("session", unit: "percent"),
            .percent(key: "weekly", card: card, title: "Weekly")
                .exportingLimit("weekly", unit: "percent"),
            .percent(key: "sonnet", card: card, title: "Sonnet")
                .exportingLimit("sonnet", unit: "percent"),
            .percent(key: "fable", card: card, title: "Fable")
                .exportingLimit("fable", unit: "percent"),
            .boundedDollars(key: "extra", card: card, title: "Extra Usage", metricLabel: "Extra usage spent",
                            limit: 100, valueWord: "spent")
                .exportingLimit("extraUsage", unit: "usd", source: .progressOrValue(kind: .dollars)),
            .rateLimitResets(card: card)
        ]
    }

    static let menuBarKeySets = [["session", "weekly"]]
}

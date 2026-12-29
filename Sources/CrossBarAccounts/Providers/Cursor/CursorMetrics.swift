import Foundation

enum CursorMetrics {
    static func descriptors(for card: AccountCard) -> [MetricDescriptor] {
        [
            .percent(key: "usage", card: card, title: "Total Usage", metricLabel: "Total usage")
                .exportingLimit("totalUsage", unit: "percent"),
            .percent(key: "auto", card: card, title: "Build Models", metricLabel: "Cursor Models")
                .exportingLimit("autoUsage", unit: "percent"),
            .percent(key: "api", card: card, title: "Other Models")
                .exportingLimit("apiUsage", unit: "percent"),
            .boundedDollars(key: "onDemand", card: card, title: "Extra Usage", metricLabel: "On-demand",
                            limit: 100, valueWord: "spent")
                .exportingLimit("onDemand", unit: "usd", source: .progressOrValue(kind: .dollars)),
            .percent(key: "grokBot", card: card, title: "Grok Bot", metricLabel: "Grok Bot usage")
                .exportingLimit("grokBot", unit: "percent"),
            .boundedCount(key: "requests", card: card, title: "Requests", limit: 500,
                          periodDurationMs: CursorUsageMapper.billingPeriodMs)
                .exportingLimit("requests", unit: "requests"),
            .values(key: "credits", card: card, title: "Credits", valueWord: "left")
                .exportingLimit("credits", kind: .balance, unit: "usd", source: .value(kind: .dollars))
        ]
    }

    static let menuBarKeySets = [["usage"], ["requests"], ["auto", "api"]]
}

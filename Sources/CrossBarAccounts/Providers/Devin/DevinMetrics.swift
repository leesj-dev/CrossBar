import Foundation

enum DevinMetrics {
    static func descriptors(for card: AccountCard) -> [MetricDescriptor] {
        [
            .percent(key: "daily", card: card, title: "Daily", metricLabel: "Daily quota")
                .exportingLimit("daily", unit: "percent"),
            .percent(key: "weekly", card: card, title: "Weekly", metricLabel: "Weekly quota")
                .exportingLimit("weekly", unit: "percent"),
            .values(key: "extra", card: card, title: "Extra Usage", metricLabel: "Extra usage balance", valueWord: "left")
                .exportingLimit("extraUsageBalance", kind: .balance, unit: "usd", source: .value(kind: .dollars))
        ]
    }

    static let menuBarKeySets = [["daily", "weekly"]]
}

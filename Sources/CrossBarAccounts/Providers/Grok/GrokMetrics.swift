import Foundation

enum GrokMetrics {
    static func descriptors(for card: AccountCard) -> [MetricDescriptor] {
        [
            .percent(key: "weekly", card: card, title: "Weekly", metricLabel: "Weekly limit")
                .exportingLimit("weekly", unit: "percent"),
            .badge(key: "payAsYouGo", card: card, title: "Extra Usage", metricLabel: "Pay as you go")
        ]
    }

    static let menuBarKeySets = [["weekly"]]
}

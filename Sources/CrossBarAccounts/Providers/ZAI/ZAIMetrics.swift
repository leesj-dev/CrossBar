import Foundation

enum ZAIMetrics {
    static func descriptors(for card: AccountCard) -> [MetricDescriptor] {
        [
            .percent(key: "session", card: card, title: "Session")
                .exportingLimit("session", unit: "percent"),
            .percent(key: "weekly", card: card, title: "Weekly")
                .exportingLimit("weekly", unit: "percent"),
            .boundedCount(key: "webSearches", card: card, title: "Web Searches", limit: 0)
                .exportingLimit("webSearches", unit: "searches"),
            .rateLimitResets(card: card)
        ]
    }

    static let menuBarKeySets = [["session", "weekly"]]
}

import Foundation

enum OpenRouterMetrics {
    static func descriptors(for card: AccountCard) -> [MetricDescriptor] {
        [
            .values(key: "balance", card: card, title: "Balance", valueWord: "left")
                .exportingLimit("balance", kind: .balance, unit: "usd", source: .value(kind: .dollars)),
            .boundedDollars(key: "keyLimit", card: card, title: "Key Limit", limit: 100)
                .exportingLimit("keyLimit", unit: "usd"),
            .boundedDollars(key: "budget", card: card, title: "Budget", limit: 100),
            .boundedCount(key: "freeRequests", card: card, title: "Free Requests", limit: 50)
        ]
    }

    static let menuBarKeySets = [["balance", "keyLimit"]]
}

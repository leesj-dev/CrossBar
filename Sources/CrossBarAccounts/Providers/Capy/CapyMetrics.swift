import Foundation

enum CapyMetrics {
    static func descriptors(for card: AccountCard) -> [MetricDescriptor] {
        [
            balance("credits", card: card, title: "Credits", kind: .dollars)
                .exportingLimit("credits", kind: .balance, unit: "usd", source: .progressOrValue(kind: .dollars)),
            balance("reviewCredits", card: card, title: "Reviews", kind: .count)
                .exportingLimit("reviewCredits", kind: .balance, unit: "credits", source: .progressOrValue(kind: .count)),
            balance("machineMinutes", card: card, title: "Minutes", kind: .count)
                .exportingLimit("machineMinutes", kind: .balance, unit: "minutes", source: .progressOrValue(kind: .count))
        ]
    }

    static let menuBarKeySets = [["credits"]]

    private static func balance(_ key: String, card: AccountCard, title: String, kind: MetricKind) -> MetricDescriptor {
        var sample = MetricReading(title: title, kind: kind, used: 0, limit: nil)
        sample.isGrantedBalance = true
        return MetricDescriptor(card: card, key: key, metricLabel: title, sample: sample)
    }
}

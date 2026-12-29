import Foundation

enum OpenCodeMetrics {
    static func descriptors(for card: AccountCard) -> [MetricDescriptor] {
        [
            .percent(key: "session", card: card, title: "Session", sessionStartSignal: .missingResetDate)
                .exportingLimit("session", unit: "percent"),
            .percent(key: "weekly", card: card, title: "Weekly")
                .exportingLimit("weekly", unit: "percent"),
            .percent(key: "monthly", card: card, title: "Monthly")
                .exportingLimit("monthly", unit: "percent")
        ]
    }

    static let menuBarKeySets = [["session", "weekly"]]
}

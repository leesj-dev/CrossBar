import Foundation

extension MetricDescriptor {
    static func percent(
        key: String,
        card: AccountCard,
        title: String,
        metricLabel: String? = nil,
        periodDurationMs: Int? = nil,
        sessionStartSignal: MetricReading.SessionStartSignal? = nil
    ) -> MetricDescriptor {
        var sample = MetricReading(title: title, kind: .percent, used: 0, limit: 100, periodDurationMs: periodDurationMs)
        sample.sessionStartSignal = sessionStartSignal
        return MetricDescriptor(card: card, key: key, metricLabel: metricLabel ?? title, sample: sample)
    }

    static func boundedDollars(
        key: String,
        card: AccountCard,
        title: String,
        metricLabel: String? = nil,
        limit: Double,
        valueWord: String? = nil
    ) -> MetricDescriptor {
        MetricDescriptor(card: card, key: key, metricLabel: metricLabel ?? title,
                         sample: MetricReading(title: title, kind: .dollars, used: 0, limit: limit, unboundedValueWord: valueWord))
    }

    static func boundedCount(
        key: String,
        card: AccountCard,
        title: String,
        metricLabel: String? = nil,
        limit: Double,
        periodDurationMs: Int? = nil
    ) -> MetricDescriptor {
        MetricDescriptor(card: card, key: key, metricLabel: metricLabel ?? title,
                         sample: MetricReading(title: title, kind: .count, used: 0, limit: limit,
                                               periodDurationMs: periodDurationMs))
    }

    static func values(
        key: String,
        card: AccountCard,
        title: String,
        metricLabel: String? = nil,
        valueWord: String? = nil,
        showsResetExpiries: Bool = false
    ) -> MetricDescriptor {
        var sample = MetricReading(title: title, kind: .dollars, used: 0, limit: nil,
                                   unboundedValueWord: valueWord)
        sample.showsResetExpiries = showsResetExpiries
        return MetricDescriptor(card: card, key: key, metricLabel: metricLabel ?? title, sample: sample)
    }

    static func badge(
        key: String,
        card: AccountCard,
        title: String,
        metricLabel: String? = nil
    ) -> MetricDescriptor {
        MetricDescriptor(card: card, key: key, metricLabel: metricLabel ?? title,
                         sample: MetricReading(title: title, kind: .count, used: 0, limit: nil))
    }

    static func rateLimitResets(card: AccountCard) -> MetricDescriptor {
        .values(key: "rateLimitResets", card: card, title: "Limit Resets", metricLabel: "Rate Limit Resets",
                showsResetExpiries: true)
            .exportingLimit("rateLimitResets", kind: .balance, unit: "resets", source: .value(kind: .count, label: "available"))
    }
}

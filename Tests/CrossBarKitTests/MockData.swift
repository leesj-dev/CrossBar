import SwiftUI
@testable import CrossBarAccounts
@testable import CrossBarKit

enum MockData {
    static let claude = AccountCard(id: "claude", kind: .claude)
    static let codex = AccountCard(id: "codex", kind: .codex)
    static let claudeWork = AccountCard(id: "claude2", kind: .claude, accountLabel: "Work")

    static let cards: [AccountCard] = [claude, codex, claudeWork]

    static let descriptors: [MetricDescriptor] = [
        percent(key: "session", card: claude, title: "Session", used: 0),
        percent(key: "weekly", card: claude, title: "Weekly", used: 34),
        amount(key: "extra", card: claude, title: "Extra usage", used: 217.59),
        amount(key: "today", card: claude, title: "Today", used: 64.20),

        percent(key: "session", card: codex, title: "Session", used: 80),
        percent(key: "weekly", card: codex, title: "Weekly", used: 20),
        countBounded(key: "credits", card: codex, title: "Extra Usage", used: 320, limit: 1000),
        amount(key: "today", card: codex, title: "Today", used: 569.09),

        percent(key: "usage", card: claudeWork, title: "Usage", used: 98),
        amount(key: "credits", card: claudeWork, title: "Credits", used: 12.48),
        countBounded(key: "requests", card: claudeWork, title: "Requests", used: 412, limit: 500),
        amount(key: "today", card: claudeWork, title: "Today", used: 12.48)
    ]

    static func descriptors(for cardID: String) -> [MetricDescriptor] {
        descriptors.filter { $0.cardID == cardID }
    }

    private static func percent(key: String, card: AccountCard, title: String, used: Double) -> MetricDescriptor {
        descriptor(
            key,
            card,
            title,
            MetricReading(title: title, kind: .percent, used: used, limit: 100)
        )
    }

    private static func countBounded(key: String, card: AccountCard, title: String, used: Double, limit: Double) -> MetricDescriptor {
        descriptor(key, card, title, MetricReading(title: title, kind: .count, used: used, limit: limit))
    }

    private static func amount(key: String, card: AccountCard, title: String, used: Double) -> MetricDescriptor {
        descriptor(
            key,
            card,
            title,
            MetricReading(title: title, kind: .dollars, used: used, limit: nil)
        )
    }

    private static func descriptor(
        _ key: String,
        _ card: AccountCard,
        _ title: String,
        _ data: MetricReading
    ) -> MetricDescriptor {
        MetricDescriptor(
            card: card,
            key: key,
            metricLabel: title,
            sample: data
        )
    }
}

extension CardRegistry {
    static let mock = CardRegistry(
        cards: MockData.cards,
        descriptors: MockData.descriptors
    )
}

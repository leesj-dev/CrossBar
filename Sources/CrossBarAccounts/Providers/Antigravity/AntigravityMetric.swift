import Foundation

struct AntigravityMetric {
    enum Window: String {
        case session = "5h"
        case weekly

        var periodMs: Int { self == .session ? MetricPeriod.sessionMs : MetricPeriod.weekMs }
    }

    let id: String
    let window: Window
    let label: String
    let key: String
    let title: String
    let exportKey: String

    static let all = [
        Self(id: "gemini-5h", window: .session, label: "Session", key: "geminiPro",
             title: "Gemini 5h", exportKey: "geminiSession"),
        Self(id: "gemini-weekly", window: .weekly, label: "Weekly", key: "geminiWeekly",
             title: "Gemini Weekly", exportKey: "geminiWeekly"),
        Self(id: "gemini-argon-wtu-weekly", window: .weekly, label: "Argon Weekly", key: "argonWeekly",
             title: "Argon Weekly", exportKey: "argonWeekly"),
        Self(id: "3p-5h", window: .session, label: "Claude", key: "claude",
             title: "Other 5h", exportKey: "nonGeminiSession"),
        Self(id: "3p-weekly", window: .weekly, label: "Claude Weekly", key: "claudeWeekly",
             title: "Other Weekly", exportKey: "nonGeminiWeekly")
    ]

    static func descriptors(for card: AccountCard) -> [MetricDescriptor] {
        all.map { metric in
            .percent(key: metric.key, card: card, title: metric.title, metricLabel: metric.label,
                     periodDurationMs: metric.window.periodMs, sessionStartSignal: metric.window == .session ? .missingResetDate : nil)
                .exportingLimit(metric.exportKey, unit: "percent")
        }
    }

    static let menuBarKeySets = [["geminiPro", "geminiWeekly"], ["claude", "claudeWeekly"], ["argonWeekly"]]
}

import Foundation

/// What `/api/v1/key` says about the key that calls it. A management key cannot run inference; the
/// account's credits come from `/api/v1/credits` instead.
struct OpenRouterKey: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case management
        case standard
    }

    var kind: Kind
    var plan: String?
    /// Key Limit, Budget and Free Requests, each when OpenRouter reports one.
    var lines: [MetricLine]
}

enum OpenRouterUsageMapper {
    static func key(_ body: Data, now: Date = Date()) throws -> OpenRouterKey {
        guard let data = dataObject(body), let isManagement = data["is_management_key"] as? Bool else {
            throw ProviderError.invalidResponse
        }
        let plan = (data["is_free_tier"] as? Bool).map { $0 ? "Free" : "Pay-as-you-go" }
        let lines = try [keyLimitLine(data, now: now), budgetLine(data, now: now), freeRequestsLine(data, now: now)]
        return OpenRouterKey(kind: isManagement ? .management : .standard, plan: plan, lines: lines.compactMap { $0 })
    }

    static func creditsLines(_ body: Data) throws -> [MetricLine] {
        guard let data = dataObject(body),
              let totalCredits = ProviderParse.number(data["total_credits"]),
              let totalUsage = ProviderParse.number(data["total_usage"]) else {
            throw ProviderError.invalidResponse
        }
        let balance = max(0, max(0, totalCredits) - max(0, totalUsage))
        return [.values(label: "Balance", values: [MetricValue(number: balance, kind: .dollars)])]
    }

    private static func dataObject(_ body: Data) -> [String: Any]? {
        ProviderParse.jsonObject(body)?["data"] as? [String: Any]
    }

    private static func keyLimitLine(_ key: [String: Any], now: Date) throws -> MetricLine? {
        guard let limit = ProviderParse.number(key["limit"]), limit > 0 else { return nil }
        guard let remaining = ProviderParse.number(key["limit_remaining"]) else { throw ProviderError.invalidResponse }
        return progress("Key Limit", used: max(0, limit - max(0, remaining)), limit: limit, format: .dollars,
                        resets: key["limit_reset"] as? String, now: now)
    }

    /// The budget OpenRouter checks this key's requests against.
    private static func budgetLine(_ key: [String: Any], now: Date) throws -> MetricLine? {
        guard let budget = key["effective_budget"] as? [String: Any],
              let limit = ProviderParse.number(budget["limit_usd"]), limit > 0 else { return nil }
        guard let spend = ProviderParse.number(budget["spend_usd"]) else { throw ProviderError.invalidResponse }
        return progress("Budget", used: max(0, spend), limit: limit, format: .dollars,
                        resets: budget["reset_interval"] as? String, now: now)
    }

    /// The account's free-model requests for the UTC day.
    private static func freeRequestsLine(_ key: [String: Any], now: Date) throws -> MetricLine? {
        guard let free = key["free_model_daily_requests"] as? [String: Any],
              let limit = ProviderParse.number(free["limit"]), limit > 0 else { return nil }
        guard let used = ProviderParse.number(free["used"]) else { throw ProviderError.invalidResponse }
        return progress("Free Requests", used: max(0, used), limit: limit, format: .count(suffix: "requests"),
                        resets: "daily", now: now)
    }

    private static func progress(
        _ label: String, used: Double, limit: Double, format: ProgressFormat, resets period: String?, now: Date
    ) -> MetricLine {
        let window = period.flatMap { resetPeriods[$0] }.flatMap { utc.dateInterval(of: $0, for: now) }
        return .progress(label: label, used: used, limit: limit, format: format, resetsAt: window?.end,
                         periodDurationMs: window.map { Int($0.duration * 1000) })
    }

    private static let resetPeriods: [String: Calendar.Component] = ["daily": .day, "weekly": .weekOfYear, "monthly": .month]

    /// OpenRouter's days, limits and budgets reset at midnight UTC, and its weeks start on Monday.
    static let utc: Calendar = {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()
}

import CrossBarMessages
import CrossBarUsage
import Foundation

/// Tokens, and USD of what could be priced.
struct UsageSum: Encodable, Equatable {
    var tokens = 0
    var cost = 0.0

    /// Holds within what a number can be, whatever a Mac told.
    mutating func add(_ more: UsageSum) {
        let (sum, overflow) = tokens.addingReportingOverflow(more.tokens)
        tokens = overflow ? Int.max : sum
        if (cost + more.cost).isFinite { cost += more.cost }
    }
}

extension UsageSum {
    init(_ amount: UsagePart.Amount) { self.init(tokens: amount.tokens.total, cost: amount.cost) }
}

/// What a phone asks the usage of.
enum UsageSpan: Equatable {
    /// The last clock hours, the current one included.
    case hours(Int)
    /// The last days, today included.
    case days(Int)
    /// One day by the hour, counted from 1970-01-01.
    case day(Int)

    /// Exactly one of `period` and `day` has to be there. The hours of a week tell the page how high a usual one is.
    init?(period: String?, day: String?, bucket: String?) {
        switch (period, day, bucket) {
        case ("24h", nil, nil): self = .hours(24)
        case ("7d", nil, "hour"): self = .hours(7 * 24)
        case ("7d", nil, nil): self = .days(7)
        case ("30d", nil, nil): self = .days(30)
        case (nil, let day?, nil):
            guard let start = Clock.parse("\(day)T00:00:00Z") else { return nil }
            self = .day(Clock.utcDay(start))
        default: return nil
        }
    }

    /// In order and without gaps.
    func bounds(now: Int, zone: TimeZone) -> [(start: Int, end: Int)] {
        switch self {
        case .hours(let count):
            return Limits.hours(count, now: now, zone: zone)
        case .days(let count):
            let today = Clock.day(now, zone: zone)
            let midnights = (1 - count...1).map { Clock.local(day: today, adding: $0, hour: 0, zone: zone) }
            return zip(midnights, midnights.dropFirst()).map { (start: $0, end: $1) }
        case .day(let day):
            let end = Clock.local(day: day, adding: 1, hour: 0, zone: zone)
            return stride(from: Clock.local(day: day, hour: 0, zone: zone), to: end, by: 3600).map { ($0, min($0 + 3600, end)) }
        }
    }
}

/// What all Macs used, by model and by tool.
struct UsageAnswer: Encodable {
    struct Model: Encodable {
        var name: String
        var color: String?
        var tokens: Int
        var cost: Double
    }

    struct Tool: Encodable {
        var id: Harness
        var name: String
        var tokens: Int
        var cost: Double
    }

    struct Bucket: Encodable {
        var start: String
        var end: String
        var models: [Model]
    }

    var bucket: String
    var buckets: [Bucket]
    var models: [Model]
    var tools: [Tool]
}

/// The usage that fills a limit.
private struct LimitUsage {
    var harness: Harness
    var counts: (_ model: String) -> Bool

    /// By the names under which the app exports the limits. Nothing tells which models fill Codex's Spark limits.
    init?(provider: String, resource: String) {
        func family(_ name: String) -> (String) -> Bool { { ModelIdentity.colorMeta($0).family == name } }
        func antigravity(_ key: CostKey) -> (String) -> Bool { { UsageReport.costKey(.antigravity, model: $0) == key.rawValue } }
        switch (provider, resource) {
        case ("claude", "session"), ("claude", "weekly"): self.init(harness: .claude)
        case ("claude", "sonnet"), ("claude", "fable"): self.init(harness: .claude, counts: family(resource))
        case ("codex", "session"), ("codex", "weekly"): self.init(harness: .codex)
        case ("antigravity", "geminiSession"), ("antigravity", "geminiWeekly"):
            self.init(harness: .antigravity, counts: antigravity(.antigravity))
        case ("antigravity", "nonGeminiSession"), ("antigravity", "nonGeminiWeekly"):
            self.init(harness: .antigravity, counts: antigravity(.antigravityOther))
        case ("antigravity", "argonWeekly"):
            self.init(harness: .antigravity) { ModelIdentity.id($0).hasPrefix("gemini-4-argon") }
        default: return nil
        }
    }

    init(harness: Harness, counts: @escaping (String) -> Bool = { _ in true }) {
        self.harness = harness
        self.counts = counts
    }
}

extension ServerState {
    /// What all Macs used on the UTC days of these times, each part once.
    private func allUsage(from: Int, to: Int, now: Int) throws -> [UsagePart] {
        // What a weekly limit's history needs, the longest there is.
        let recent = Clock.utcDay(now) - 40
        var once = UsageOnce()
        return try ([macID] + others.keys.sorted()).flatMap { mac in
            try database.usage(of: mac, from: Clock.utcDay(from), to: Clock.utcDay(to), recent: recent).compactMap { part in
                guard let amount = once.add(part) else { return nil }
                var part = part
                part.amount = amount
                return part
            }
        }
    }

    func usage(_ span: UsageSpan, now: Int, zone: TimeZone) throws -> UsageAnswer {
        let bounds = span.bounds(now: now, zone: zone)
        var buckets = bounds.map { _ in [String: UsageSum]() }
        var models: [String: UsageSum] = [:]
        var tools: [Harness: UsageSum] = [:]
        // By the engine's name for a model, because these take several regular expressions. Nil for what the app
        // doesn't show either.
        var names: [String: String?] = [:]
        // One of the ids that share a display name.
        var ids: [String: String] = [:]
        for part in try allUsage(from: bounds.first?.start ?? 0, to: bounds.last?.end ?? 0, now: now) {
            guard let index = bounds.lastIndex(where: { $0.start <= part.start }), part.start < bounds[index].end else { continue }
            let name = names[part.model] ?? {
                let id = ModelIdentity.id(part.model)
                let name = id == ModelIdentity.autoReviewID ? nil : ModelIdentity.displayName(id)
                names[part.model] = .some(name)
                if let name { ids[name] = min(ids[name] ?? id, id) }
                return name
            }()
            guard let name else { continue }
            let sum = UsageSum(part.amount)
            buckets[index][name, default: UsageSum()].add(sum)
            models[name, default: UsageSum()].add(sum)
            tools[part.harness, default: UsageSum()].add(sum)
        }

        let colors = ModelIdentity.oklchMap(forIDs: Array(ids.values)).mapValues { "oklch(\($0.l) \($0.c) \($0.h))" }
        func shown(_ models: [String: UsageSum], color: (String) -> String? = { _ in nil }) -> [UsageAnswer.Model] {
            models.sorted { $0.key < $1.key }.map { name, sum in
                UsageAnswer.Model(name: name, color: color(name), tokens: sum.tokens, cost: sum.cost)
            }
        }
        var bucket = "hour"
        if case .days = span { bucket = "day" }
        return UsageAnswer(
            bucket: bucket,
            buckets: zip(bounds, buckets).map { bounds, models in
                UsageAnswer.Bucket(
                    start: Clock.localText(bounds.start, zone: zone), end: Clock.localText(bounds.end, zone: zone), models: shown(models))
            },
            models: shown(models) { name in ids[name].flatMap { colors[$0] } },
            tools: Harness.allCases.compactMap { tool in
                tools[tool].map { UsageAnswer.Tool(id: tool, name: tool.displayName, tokens: $0.tokens, cost: $0.cost) }
            })
    }

    /// The history of a limit, with the usage that filled it when that can be told.
    func history(account: String, resource: String, withUsage: Bool, now: Int, zone: TimeZone) throws -> LimitHistory {
        var history = try database.history(account: account, resource: resource, now: now, zone: zone)
        let provider = AccountKey(rawValue: account).provider
        guard let since = history.since, history.windowSeconds > 0,
              let limit = LimitUsage(provider: provider, resource: resource)
        else { return history }
        let counted = (history.slots.map(\.counted) + history.windows.map(\.counted)).compactMap(\.self)
        let from = min(counted.map(\.lowerBound).min() ?? since, since)
        // The logs don't say which account a session used.
        let accounts = try database.accounts(from: from, to: now) + allAccounts().map(\.key.rawValue)
        guard accounts.allSatisfy({ $0 == account || AccountKey(rawValue: $0).provider != provider }) else { return history }
        history.usage = withUsage ? .included : .available
        guard withUsage, let to = counted.map(\.upperBound).max() else { return history }

        var counts: [String: Bool] = [:]
        var quarters: [Int: UsageSum] = [:]
        for part in try allUsage(from: from, to: to, now: now) where part.harness == limit.harness {
            let isCounted = counts[part.model] ?? limit.counts(part.model)
            counts[part.model] = isCounted
            if isCounted { quarters[part.start, default: UsageSum()].add(UsageSum(part.amount)) }
        }
        let ordered = quarters.sorted { $0.key < $1.key }
        // Parts are quarters of an hour, so the one in which the window started counts as a whole, and so does the one
        // of the reading. Providers can report a reset a moment before the hour.
        func sum(_ range: Range<Int>) -> UsageSum {
            // An idle reading from before its window started.
            guard !range.isEmpty else { return UsageSum() }
            let near = min(range.lowerBound, Clock.endOfTime) + 60
            let start = near - near % UsagePart.length
            return ordered.reduce(into: UsageSum()) { sum, quarter in
                if quarter.key >= start, quarter.key < range.upperBound { sum.add(quarter.value) }
            }
        }
        for index in history.slots.indices { history.slots[index].usage = history.slots[index].counted.map(sum) }
        for index in history.windows.indices { history.windows[index].usage = history.windows[index].counted.map(sum) }
        return history
    }
}

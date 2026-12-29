import Foundation

/// A calendar day "YYYY-MM-DD". Comparison and arithmetic use the proleptic Gregorian calendar and ignore time zones.
public struct UsageDay: RawRepresentable, Codable, Comparable, Hashable, Sendable {
    public let rawValue: String

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    public init?(rawValue: String) {
        let b = Array(rawValue.utf8)
        guard b.count == 10, b[4] == 0x2D, b[7] == 0x2D else { return nil }
        func number(_ range: Range<Int>) -> Int? {
            var value = 0
            for i in range {
                guard b[i] >= 0x30, b[i] <= 0x39 else { return nil }
                value = value * 10 + Int(b[i] - 0x30)
            }
            return value
        }
        guard let year = number(0..<4), let month = number(5..<7), let day = number(8..<10), year >= 1 else { return nil }
        var parts = DateComponents()
        parts.year = year
        parts.month = month
        parts.day = day
        guard let date = Self.calendar.date(from: parts) else { return nil }
        let back = Self.calendar.dateComponents([.year, .month, .day], from: date)
        guard back.year == year, back.month == month, back.day == day else { return nil }
        self.rawValue = rawValue
    }

    public init(date: Date, timeZone: TimeZone) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        rawValue = String(format: "%04d-%02d-%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1)
    }

    private var anchor: Date {
        let year = Int(rawValue.prefix(4))!
        let month = Int(rawValue.dropFirst(5).prefix(2))!
        let day = Int(rawValue.suffix(2))!
        return Self.calendar.date(from: DateComponents(year: year, month: month, day: day))!
    }

    public func adding(days: Int) -> UsageDay {
        let moved = Self.calendar.date(byAdding: .day, value: days, to: anchor)!
        return UsageDay(date: moved, timeZone: Self.calendar.timeZone)
    }

    /// Whole days from `self` to `other` (negative when `other` is earlier).
    public func distance(to other: UsageDay) -> Int {
        Self.calendar.dateComponents([.day], from: anchor, to: other.anchor).day ?? 0
    }

    public static func < (lhs: UsageDay, rhs: UsageDay) -> Bool { lhs.rawValue < rhs.rawValue }

    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let day = UsageDay(rawValue: text) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Invalid usage day: \(text)"))
        }
        self = day
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct UsageRow: Codable, Hashable, Sendable {
    public var harness: Harness
    /// Model name as the engine reports it. Display uses `ModelIdentity.id(model)`.
    public var model: String
    /// Top of the local hour containing the events, in the report's time zone.
    public var hourStart: Date
    /// Calendar day of `hourStart` in the same time zone.
    public var date: UsageDay
    public var requests: Int
    public var tokens: TokenCounts
    /// USD of the priced requests.
    public var cost: Double
    public var pricedRequests: Int
    /// Tokens of the priced requests.
    public var pricedTokens: Int
    /// Distinct session keys (`harness:id`) among the row's events.
    public var sessionKeys: Set<String>

    public var unpricedRequests: Int { requests - pricedRequests }

    public init(harness: Harness, model: String, hourStart: Date, date: UsageDay, requests: Int,
                tokens: TokenCounts, cost: Double = 0, pricedRequests: Int = 0, pricedTokens: Int = 0,
                sessionKeys: Set<String> = []) {
        self.harness = harness
        self.model = model
        self.hourStart = hourStart
        self.date = date
        self.requests = requests
        self.tokens = tokens
        self.cost = cost
        self.pricedRequests = pricedRequests
        self.pricedTokens = pricedTokens
        self.sessionKeys = sessionKeys
    }
}

/// One session's usage, its files' events de-duplicated among themselves.
public struct SessionUsage: Codable, Hashable, Sendable {
    public var requests: Int
    public var tokens: TokenCounts
    /// USD of the priced requests.
    public var cost: Double
    public var pricedRequests: Int
    /// The model of the session's latest event.
    public var lastModel: String?

    public init(requests: Int = 0, tokens: TokenCounts = .zero, cost: Double = 0, pricedRequests: Int = 0, lastModel: String? = nil) {
        self.requests = requests
        self.tokens = tokens
        self.cost = cost
        self.pricedRequests = pricedRequests
        self.lastModel = lastModel
    }

    /// This session's usage plus another's, as when a session counts the subagents it started.
    public func merging(_ other: SessionUsage) -> SessionUsage {
        SessionUsage(
            requests: requests + other.requests, tokens: tokens + other.tokens, cost: cost + other.cost,
            pricedRequests: pricedRequests + other.pricedRequests, lastModel: lastModel ?? other.lastModel)
    }

    /// `model` is nil when it was not the session itself.
    mutating func add(tokens: TokenCounts, cost price: Double?, model: String?, timestamp: Date, latest: inout Date?) {
        requests += 1
        self.tokens += tokens
        if let price {
            cost += price
            pricedRequests += 1
        }
        if let model, latest.map({ timestamp >= $0 }) ?? true {
            latest = timestamp
            lastModel = model
        }
    }
}

/// The `UsageReport.costKey`s that a burn rate is made from. Macs send them to each other.
public enum CostKey: String, CaseIterable, Sendable {
    case claude
    case codex
    case antigravity
    /// Antigravity's models that aren't Gemini.
    case antigravityOther
}

public struct UsageReport: Codable, Sendable {
    public var rows: [UsageRow]
    /// De-duplicated events in first-seen order.
    public var events: [UsageEvent]
    /// Usage by session, keyed `claude:<session id>` or `codex:<session id>` (lowercased).
    public var sessions: [String: SessionUsage]
    public var skipped: Int
    public var timeZone: String
    public var updatedAt: Date

    public init(rows: [UsageRow], events: [UsageEvent], sessions: [String: SessionUsage] = [:], skipped: Int,
                timeZone: String, updatedAt: Date) {
        self.rows = rows
        self.events = events
        self.sessions = sessions
        self.skipped = skipped
        self.timeZone = timeZone
        self.updatedAt = updatedAt
    }

    /// How long a step of `tenMinuteCosts` is, in seconds.
    public static let costStep = 600

    /// The limits that a request fills: the tool's, but Antigravity limits Gemini and the models of others apart.
    public static func costKey(_ harness: Harness, model: String) -> String {
        harness == .antigravity && !model.lowercased().hasPrefix("gemini") ? CostKey.antigravityOther.rawValue : harness.rawValue
    }

    public static let empty = UsageReport(
        rows: [], events: [], skipped: 0, timeZone: "UTC", updatedAt: .distantPast)
}

/// What only this Mac's own history tells. It is no part of a report that is shown, joined or printed.
public struct LocalUsage: Sendable {
    /// USD of the priced requests by `UsageReport.costKey`, keyed by the start of a `costStep` in epoch seconds.
    /// The last 31 days only.
    public var tenMinuteCosts: [String: [Int: Double]]
    /// When each tool was last used.
    public var lastUse: [Harness: Date]
    /// The same usage by UTC day for the other Macs. Nil when it wasn't asked for.
    public var parts: [Int: [UsagePart]]?

    public init(tenMinuteCosts: [String: [Int: Double]] = [:], lastUse: [Harness: Date] = [:], parts: [Int: [UsagePart]]? = nil) {
        self.tenMinuteCosts = tenMinuteCosts
        self.lastUse = lastUse
        self.parts = parts
    }
}

/// What one collection of the history found.
public struct UsageCollection: Sendable {
    public var report: UsageReport
    public var local: LocalUsage

    public init(report: UsageReport, local: LocalUsage = LocalUsage()) {
        self.report = report
        self.local = local
    }
}

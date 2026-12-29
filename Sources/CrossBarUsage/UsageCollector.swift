import Foundation

/// Collects the local history through `UsageEngine` and aggregates its events into hourly rows and sessions.
public actor UsageCollector {
    private let engine: UsageEngine

    public init(engine: UsageEngine) {
        self.engine = engine
    }

    /// `includeEvents: false` returns a report with no `events` (rows only), aggregating directly from the
    /// engine's mapped output without allocating intermediate event arrays or hex event IDs. `parts: false` leaves
    /// out the parts for the other Macs.
    public func collect(timeZone: TimeZone, parts includeParts: Bool = true, includeEvents: Bool = true) async throws -> UsageCollection {
        try await engine.run { data in
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            var rows: [UsageRow.Key: UsageRow] = [:]
            var hours: [Int: Date] = [:]
            var days: [Date: UsageDay] = [:]
            var sessions: [String: (usage: SessionUsage, latest: Date?)] = [:]
            var sessionKeyCache: [SessionKeyCacheKey: String?] = [:]
            var events: [UsageEvent] = []
            var costs: [String: [Int: Double]] = [:]
            var lastUse: [Harness: Date] = [:]
            var parts: [PartKey: UsagePart] = [:]
            let firstCost = Date().addingTimeInterval(-31 * 86_400)

            let skipped = try UsageEngine.stream(data, includeID: includeEvents) { raw, makeID in
                guard let harness = raw.harness else { return }
                let cacheKey = SessionKeyCacheKey(harness: harness, sessionIndex: raw.sessionIndex)
                let key: String?
                if let cached = sessionKeyCache[cacheKey] {
                    key = cached
                } else {
                    let computed = Self.sessionKey(harness, session: raw.session)
                    sessionKeyCache[cacheKey] = computed
                    key = computed
                }
                let timestamp = Date(timeIntervalSince1970: Double(raw.timestamp) / 1000)
                lastUse[harness] = max(lastUse[harness] ?? timestamp, timestamp)
                let tokens = TokenCounts(
                    input: raw.input, output: raw.output, cacheRead: raw.cacheRead, cacheWrite: raw.cacheWrite)

                if includeEvents {
                    events.append(UsageEvent(
                        id: try makeID(), harness: harness, timestamp: timestamp, model: raw.model,
                        tokens: tokens, cost: raw.cost, sessionKey: key))
                }

                // Hours start on a quarter hour in every zone, so one lookup serves the quarter.
                let quarter = Int((timestamp.timeIntervalSince1970 / Double(UsagePart.length)).rounded(.down))
                let hour = hours[quarter] ?? calendar.dateInterval(of: .hour, for: timestamp)?.start ?? timestamp
                hours[quarter] = hour
                if includeParts {
                    parts[PartKey(quarter: quarter, harness: harness, model: raw.modelIndex, session: raw.sessionIndex), default: UsagePart(
                        start: quarter * UsagePart.length, harness: harness, model: raw.model, session: key ?? "")
                    ].amount.add(tokens: tokens, cost: raw.cost)
                }
                let day = days[hour] ?? UsageDay(date: hour, timeZone: timeZone)
                days[hour] = day
                let rowKey = UsageRow.Key(harness: harness, model: raw.model, hourStart: hour)
                rows[rowKey, default: UsageRow(
                    harness: harness, model: raw.model, hourStart: hour,
                    date: day, requests: 0, tokens: .zero)
                ].add(tokens: tokens, cost: raw.cost, sessionKey: key)

                if let cost = raw.cost, cost > 0, timestamp >= firstCost {
                    let second = Int(timestamp.timeIntervalSince1970)
                    costs[UsageReport.costKey(harness, model: raw.model), default: [:]][second - second % UsageReport.costStep, default: 0] += cost
                }

                if let key {
                    var entry = sessions[key] ?? (usage: SessionUsage(), latest: nil)
                    entry.usage.add(tokens: tokens, cost: raw.cost, model: raw.model, timestamp: timestamp, latest: &entry.latest)
                    sessions[key] = entry
                }
            }
            let sortedRows = rows.values.sorted {
                ($0.hourStart, $0.harness.rawValue, $0.model) < ($1.hourStart, $1.harness.rawValue, $1.model)
            }
            return UsageCollection(
                report: UsageReport(
                    rows: sortedRows, events: events, sessions: sessions.mapValues(\.usage), skipped: skipped,
                    timeZone: timeZone.identifier, updatedAt: Date()),
                local: LocalUsage(
                    tenMinuteCosts: costs, lastUse: lastUse,
                    parts: includeParts ? UsagePart.byDay(Array(parts.values)) : nil))
        }
    }

    private struct SessionKeyCacheKey: Hashable {
        var harness: Harness
        var sessionIndex: UInt32
    }

    private struct PartKey: Hashable {
        var quarter: Int
        var harness: Harness
        var model, session: UInt32
    }

    /// `claude:<id>` or `codex:<id>`, as the Sessions tab names a session. Codex rollouts are named
    /// `rollout-<time>-<id>`.
    static func sessionKey(_ harness: Harness, session: String) -> String? {
        let id = harness == .codex ? String(session.suffix(36)) : session
        if harness == .claude || harness == .codex, UUID(uuidString: id) == nil { return nil }
        return id.isEmpty ? nil : "\(harness.rawValue):\(id.lowercased())"
    }
}

extension UsageRow {
    struct Key: Hashable {
        var harness: Harness
        var model: String
        var hourStart: Date
    }

    fileprivate mutating func add(tokens: TokenCounts, cost price: Double?, sessionKey: String?) {
        requests += 1
        self.tokens += tokens
        if let key = sessionKey { sessionKeys.insert(key) }
        guard let price else { return }
        cost += price
        pricedRequests += 1
        pricedTokens += tokens.total
    }
}

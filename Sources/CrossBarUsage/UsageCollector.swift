import Foundation

/// Collects the local history through `UsageEngine` and aggregates its events into hourly rows and sessions.
public actor UsageCollector {
    private let engine: UsageEngine

    public init(engine: UsageEngine) {
        self.engine = engine
    }

    /// `includeEvents: false` returns a report with no `events` (rows only), aggregating directly from the
    /// engine's mapped output without allocating intermediate event arrays or hex event IDs.
    public func collect(timeZone: TimeZone, includeEvents: Bool = true) async throws -> UsageReport {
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

            let skipped = try UsageEngine.Output.stream(data, includeID: includeEvents) { raw, makeID in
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
                let quarter = Int((timestamp.timeIntervalSince1970 / 900).rounded(.down))
                let hour = hours[quarter] ?? calendar.dateInterval(of: .hour, for: timestamp)?.start ?? timestamp
                hours[quarter] = hour
                parts[PartKey(quarter: quarter, harness: harness, model: raw.modelIndex, session: raw.sessionIndex), default: UsagePart(
                    start: quarter * 900, harness: harness, model: raw.model, session: key ?? "")
                ].amount.add(tokens: tokens, cost: raw.cost)
                let day = days[hour] ?? UsageDay(date: hour, timeZone: timeZone)
                days[hour] = day
                let rowKey = UsageRow.Key(harness: harness, model: raw.model, hourStart: hour)
                rows[rowKey, default: UsageRow(
                    harness: harness, model: raw.model, hourStart: hour,
                    date: day, requests: 0, tokens: .zero)
                ].add(tokens: tokens, cost: raw.cost, sessionKey: key)

                if let cost = raw.cost, cost > 0, timestamp >= firstCost {
                    let second = Int(timestamp.timeIntervalSince1970)
                    costs[UsageReport.costKey(harness, model: raw.model), default: [:]][second - second % 600, default: 0] += cost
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
            return UsageReport(
                rows: sortedRows,
                events: includeEvents ? events : [],
                sessions: sessions.mapValues(\.usage),
                tenMinuteCosts: costs, lastUse: lastUse, parts: UsagePart.byDay(Array(parts.values)), skipped: skipped,
                timeZone: timeZone.identifier, updatedAt: Date())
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

    static func report(_ output: UsageEngine.Output, timeZone: TimeZone, includeEvents: Bool) -> UsageReport {
        var events: [UsageEvent] = []
        events.reserveCapacity(output.events.count)
        var sessions: [String: [UsageEvent]] = [:]
        for record in output.events {
            guard let harness = record.harness else { continue }
            let key = sessionKey(harness, session: record.session)
            let event = UsageEvent(
                id: record.id, harness: harness,
                timestamp: Date(timeIntervalSince1970: Double(record.timestamp) / 1000), model: record.model,
                tokens: TokenCounts(
                    input: record.input, output: record.output, cacheRead: record.cacheRead, cacheWrite: record.cacheWrite),
                cost: record.cost, sessionKey: key)
            events.append(event)
            if let key { sessions[key, default: []].append(event) }
        }
        return UsageReport(
            rows: UsageRow.aggregate(events, timeZone: timeZone),
            events: includeEvents ? events : [],
            sessions: sessions.mapValues { SessionUsage($0) },
            skipped: output.skipped, timeZone: timeZone.identifier, updatedAt: Date())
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

    /// One row per tool, model and local hour, oldest first.
    public static func aggregate(_ events: [UsageEvent], timeZone: TimeZone) -> [UsageRow] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var rows: [Key: UsageRow] = [:]
        var hours: [Int: Date] = [:]
        var days: [Date: UsageDay] = [:]
        for event in events {
            // Hours start on a quarter hour in every zone, so one lookup serves the quarter.
            let quarter = Int((event.timestamp.timeIntervalSince1970 / 900).rounded(.down))
            let hour = hours[quarter] ?? calendar.dateInterval(of: .hour, for: event.timestamp)?.start ?? event.timestamp
            hours[quarter] = hour
            let day = days[hour] ?? UsageDay(date: hour, timeZone: timeZone)
            days[hour] = day
            let key = Key(harness: event.harness, model: event.model, hourStart: hour)
            rows[key, default: UsageRow(
                harness: event.harness, model: event.model, hourStart: hour,
                date: day, requests: 0, tokens: .zero)
            ].add(tokens: event.tokens, cost: event.cost, sessionKey: event.sessionKey)
        }
        return rows.values.sorted {
            ($0.hourStart, $0.harness.rawValue, $0.model) < ($1.hourStart, $1.harness.rawValue, $1.model)
        }
    }

    fileprivate mutating func add(tokens: TokenCounts, cost price: Double?, sessionKey: String?) {
        requests += 1
        self.tokens = self.tokens + tokens
        if let key = sessionKey { sessionKeys.insert(key) }
        guard let price else { return }
        cost += price
        pricedRequests += 1
        pricedTokens += tokens.total
    }
}

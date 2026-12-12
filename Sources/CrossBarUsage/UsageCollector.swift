import Foundation

/// Collects the local history through `UsageEngine` and aggregates its events into hourly rows and sessions.
public actor UsageCollector {
    private let engine: UsageEngine

    public init(engine: UsageEngine) {
        self.engine = engine
    }

    /// `includeEvents: false` returns a report with no `events` (rows only), so a long-lived holder keeps
    /// rows instead of every event.
    public func collect(timeZone: TimeZone, includeEvents: Bool = true) async throws -> UsageReport {
        let output = try await engine.run()
        try Task.checkCancellation()
        return Self.report(output, timeZone: timeZone, includeEvents: includeEvents)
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
    private struct Key: Hashable {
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
        for event in events {
            // Hours start on a quarter hour in every zone, so one lookup serves the quarter.
            let quarter = Int((event.timestamp.timeIntervalSince1970 / 900).rounded(.down))
            let hour = hours[quarter] ?? calendar.dateInterval(of: .hour, for: event.timestamp)?.start ?? event.timestamp
            hours[quarter] = hour
            let key = Key(harness: event.harness, model: event.model, hourStart: hour)
            rows[key, default: UsageRow(
                harness: event.harness, model: event.model, hourStart: hour,
                date: UsageDay(date: hour, timeZone: timeZone), requests: 0, tokens: .zero)
            ].add(event)
        }
        return rows.values.sorted {
            ($0.hourStart, $0.harness.rawValue, $0.model) < ($1.hourStart, $1.harness.rawValue, $1.model)
        }
    }

    private mutating func add(_ event: UsageEvent) {
        requests += 1
        tokens = tokens + event.tokens
        if let key = event.sessionKey { sessionKeys.insert(key) }
        guard let price = event.cost else { return }
        cost += price
        pricedRequests += 1
        pricedTokens += event.tokens.total
    }
}

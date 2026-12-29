import Foundation

/// Collects the local history through `UsageEngine` and aggregates its events into hourly rows and sessions.
public actor UsageCollector {
    private let engine: UsageEngine
    private let codexParents: @Sendable () -> [String: String]

    /// `codexParents` tells which session started each of Codex's subagents, by lowercased ids. Their usage counts as
    /// that session's, as the engine counts it for Claude Code.
    public init(engine: UsageEngine, codexParents: @escaping @Sendable () -> [String: String] = { [:] }) {
        self.engine = engine
        self.codexParents = codexParents
    }

    /// `includeEvents: false` returns a report with no `events` (rows only), aggregating directly from the
    /// engine's mapped output without allocating intermediate event arrays or hex event IDs. `parts: false` leaves
    /// out the parts for the other Macs.
    public func collect(timeZone: TimeZone, parts includeParts: Bool = true, includeEvents: Bool = true) async throws -> UsageCollection {
        // The first time takes a second, so it goes on while the engine runs.
        let reading = Task.detached { [codexParents] in _ = codexParents() }
        return try await engine.run { data in
            await reading.value
            // Again, for the subagents that started meanwhile.
            let codexParents = codexParents()
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            var rows: [UsageRow.Key: UsageRow] = [:]
            var hours: [Int: Date] = [:]
            var days: [Date: UsageDay] = [:]
            var sessions: [String: (usage: SessionUsage, latest: Date?)] = [:]
            var sessionKeyCache: [SessionKeyCacheKey: (key: String?, isSubagent: Bool)] = [:]
            var events: [UsageEvent] = []
            var costs: [String: [Int: Double]] = [:]
            var lastUse: [Harness: Date] = [:]
            var parts: [PartKey: UsagePart] = [:]
            let firstCost = Date().addingTimeInterval(-31 * 86_400)

            let skipped = try UsageEngine.stream(data, includeID: includeEvents) { raw, makeID in
                guard let harness = raw.harness else { return }
                let cacheKey = SessionKeyCacheKey(harness: harness, sessionIndex: raw.sessionIndex)
                let (key, isSubagent) = sessionKeyCache[cacheKey] ?? {
                    let own = Self.sessionKey(harness, session: raw.session)
                    let key = harness == .codex ? own.map { Self.parentKey(of: $0, codexParents) } : own
                    sessionKeyCache[cacheKey] = (key, key != own)
                    return (key, key != own)
                }()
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
                        start: quarter * UsagePart.length, harness: harness, model: raw.model, session: key ?? "", isSubagent: isSubagent)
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
                    // The session's own latest turn names the model.
                    entry.usage.add(
                        tokens: tokens, cost: raw.cost, model: isSubagent ? nil : raw.model, timestamp: timestamp, latest: &entry.latest)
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
    /// `rollout-<time>-<id>`, and `rollout-<time>-<id>_<another id>` when they continue one.
    static func sessionKey(_ harness: Harness, session: String) -> String? {
        let id = harness == .codex ? String((session.split(separator: "_").first ?? "").suffix(36)) : session
        if harness == .claude || harness == .codex, UUID(uuidString: id) == nil { return nil }
        return id.isEmpty ? nil : "\(harness.rawValue):\(id.lowercased())"
    }

    /// The key of the session that the user started, as a subagent can start others.
    private static func parentKey(of key: String, _ parents: [String: String]) -> String {
        let prefix = Harness.codex.rawValue + ":"
        var id = String(key.dropFirst(prefix.count)), seen: Set<String> = []
        while let parent = parents[id], seen.insert(id).inserted { id = parent }
        return prefix + id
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

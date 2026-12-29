import CrossBarSessions
import CrossBarUsage
import Foundation

/// `crossbar usage`: collects the local history through the engine, as the app does, with the rates the app last
/// fetched and never the network. It needs no app bundle and never opens the Keychain.
enum UsageCommand {
    static func run(
        json: Bool,
        timezone: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) async throws -> String {
        let zone: TimeZone
        if let timezone {
            guard let named = TimeZone(identifier: timezone) else {
                throw CLIError.usage("Unknown time zone: \(timezone)")
            }
            zone = named
        } else {
            zone = .current
        }
        let rollouts = CodexRollouts(home: SessionCatalogSources.standard(environment: environment, home: home).codexHome)
        let collector = UsageCollector(
            engine: .standard(offline: true, home: home, environment: environment), codexParents: rollouts.parents)
        // Only the JSON lists the events.
        let report = try await collector.collect(timeZone: zone, parts: false, includeEvents: json).report
        return json ? try encode(report) : summary(report)
    }

    /// The report as JSON, each row with its `cost` in USD (null when none of its requests was priced) and its
    /// sessions in order.
    static func encode(_ report: UsageReport) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // The formatter is thread-safe, and nothing changes it after this.
        nonisolated(unsafe) let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        return String(decoding: try encoder.encode(PrintedReport(report: report)), as: UTF8.self)
    }

    /// The report with `PrintedRow`s written over its rows.
    private struct PrintedReport: Encodable {
        let report: UsageReport
        private enum CodingKeys: String, CodingKey { case rows }

        func encode(to encoder: any Encoder) throws {
            try report.encode(to: encoder)
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(report.rows.map(PrintedRow.init), forKey: .rows)
        }
    }

    private struct PrintedRow: Encodable {
        let row: UsageRow
        private enum CodingKeys: String, CodingKey { case cost, sessionKeys }

        func encode(to encoder: any Encoder) throws {
            try row.encode(to: encoder)
            var values = encoder.container(keyedBy: CodingKeys.self)
            // An optional encoded this way is written as null rather than left out.
            try values.encode(row.pricedRequests > 0 ? row.cost : nil, forKey: .cost)
            try values.encode(row.sessionKeys.sorted(), forKey: .sessionKeys)
        }
    }

    static func summary(_ report: UsageReport) -> String {
        var lines = [
            // Each event counts as one request of one row.
            "events \(report.rows.reduce(0) { $0 + $1.requests }), skipped \(report.skipped)",
            "time zone \(report.timeZone)"
        ]
        for harness in Harness.allCases {
            let rows = report.rows.filter { $0.harness == harness }
            let tokens = rows.reduce(TokenCounts.zero) { $0 + $1.tokens }
            let requests = rows.reduce(0) { $0 + $1.requests }
            let cost = rows.reduce(0) { $0 + $1.cost }
            let unpriced = rows.contains { $0.unpricedRequests > 0 } ? " (some requests unpriced)" : ""
            lines.append("""
            \(harness.rawValue): \(requests) requests, input \(tokens.input), output \(tokens.output), \
            cache read \(tokens.cacheRead), cache write \(tokens.cacheWrite), \
            cost $\(String(format: "%.2f", cost))\(unpriced)
            """)
        }
        return lines.joined(separator: "\n")
    }
}

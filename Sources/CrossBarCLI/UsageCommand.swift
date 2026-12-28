import CrossBarUsage
import Foundation

/// `crossbar usage`: collects the local history through the engine, as the app does, with the rates the app last
/// fetched and never the network. It needs no app bundle and never opens the Keychain.
enum UsageCommand {
    struct Output {
        var stdout: String
        var stderr: [String]
    }

    static func run(
        json: Bool,
        timezone: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) async throws -> Output {
        let zone: TimeZone
        if let timezone {
            guard let named = TimeZone(identifier: timezone) else {
                throw CLIError.usage("Unknown time zone: \(timezone)")
            }
            zone = named
        } else {
            zone = .current
        }
        let collector = UsageCollector(engine: .standard(offline: true, home: home, environment: environment))
        let report = try await collector.collect(timeZone: zone)
        let text = json ? try encode(report) : summary(report)
        return Output(stdout: text, stderr: [])
    }

    /// The report as JSON, each row with its `cost` in USD (null when none of its requests was priced).
    static func encode(_ report: UsageReport) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        guard var object = try JSONSerialization.jsonObject(with: encoder.encode(report)) as? [String: Any],
              var rows = object["rows"] as? [[String: Any]], rows.count == report.rows.count else {
            return String(decoding: try encoder.encode(report), as: UTF8.self)
        }
        for index in rows.indices {
            let row = report.rows[index]
            rows[index]["cost"] = row.pricedRequests > 0 ? row.cost : NSNull()
        }
        object["rows"] = rows
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    static func summary(_ report: UsageReport) -> String {
        var lines = [
            "events \(report.events.count), skipped \(report.skipped)",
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

import CrossBarUsage
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarCLI

final class CLIArgumentsTests: XCTestCase {
    func testParsesNoProviderWhenNoneIsGiven() throws {
        XCTAssertEqual(try CLICommand.parse([]), .limits(provider: nil, force: false))
    }

    func testParsesHelpAndVersionFlags() throws {
        XCTAssertEqual(try CLICommand.parse(["-h"]), .help)
        XCTAssertEqual(try CLICommand.parse(["--help"]), .help)
        XCTAssertEqual(try CLICommand.parse(["-v"]), .version)
        XCTAssertEqual(try CLICommand.parse(["--version"]), .version)
        XCTAssertEqual(try CLICommand.parse(["-v", "--help"]), .help)
        XCTAssertEqual(try CLICommand.parse(["--force", "-v"]), .version)
    }

    func testAcceptsZeroSevensForceFlag() throws {
        XCTAssertEqual(try CLICommand.parse(["--force", "Codex"]), .limits(provider: "codex", force: true))
    }

    func testRejectsUnknownOptionsAndMultipleProviders() {
        XCTAssertThrowsError(try CLICommand.parse(["--json"]))
        XCTAssertThrowsError(try CLICommand.parse(["claude", "codex"]))
    }
}

final class ImportHistoryArgumentsTests: XCTestCase {
    func testParsesImportHistory() throws {
        XCTAssertEqual(
            try CLICommand.parse(["import-history", "--from", "Old/sessions.db", "--accounts", "accounts.json"]),
            .importHistory(from: "Old/sessions.db", accounts: "accounts.json", dryRun: false))
        XCTAssertEqual(
            try CLICommand.parse(["import-history", "--dry-run", "--accounts", "a", "--from", "b"]),
            .importHistory(from: "b", accounts: "a", dryRun: true))
        XCTAssertEqual(try CLICommand.parse(["import-history", "--help"]), .help)
    }

    func testRejectsBadImportHistoryArguments() {
        for arguments in [
            [], ["--from", "a"], ["--accounts", "a"], ["--from"], ["--from", "--accounts", "a"], ["--from", "", "--accounts", "a"],
            ["--from", "a", "--accounts", "b", "c"], ["--from", "a", "--accounts", "b", "--force"]
        ] {
            XCTAssertThrowsError(try CLICommand.parse(["import-history"] + arguments), "\(arguments)")
        }
    }
}

final class UsageCommandTests: XCTestCase {
    func testParsesUsageOptions() throws {
        XCTAssertEqual(try CLICommand.parse(["usage"]), .usage(json: false, timeZone: nil))
        XCTAssertEqual(try CLICommand.parse(["usage", "--json"]), .usage(json: true, timeZone: nil))
        XCTAssertEqual(
            try CLICommand.parse(["usage", "--json", "--timezone", "Asia/Seoul"]),
            .usage(json: true, timeZone: "Asia/Seoul"))
    }

    func testRejectsBadUsageArguments() {
        XCTAssertThrowsError(try CLICommand.parse(["usage", "--timezone"]))
        XCTAssertThrowsError(try CLICommand.parse(["usage", "--timezone", "--json"]))
        XCTAssertThrowsError(try CLICommand.parse(["usage", "claude"]))
        XCTAssertThrowsError(try CLICommand.parse(["usage", "--force"]))
    }

    func testJSONWritesAnUnpricedCostAsNullAndSessionsInOrder() throws {
        let start = Date(timeIntervalSince1970: 1_798_383_600)
        let row = UsageRow(
            harness: .claude, model: "m", hourStart: start, date: UsageDay(date: start, timeZone: .gmt), requests: 1,
            tokens: TokenCounts(input: 1), sessionKeys: ["claude:c", "claude:a", "claude:d", "claude:b"])
        var priced = row
        (priced.cost, priced.pricedRequests) = (0.1, 1)
        let text = try UsageCommand.encode(UsageReport(
            rows: [row, priced], events: [], skipped: 2, timeZone: "UTC", updatedAt: start))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(object.keys.sorted(), ["events", "rows", "sessions", "skipped", "timeZone", "updatedAt"])
        let rows = try XCTUnwrap(object["rows"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0.keys.sorted() }, Array(repeating: [
            "cost", "date", "harness", "hourStart", "model", "pricedRequests", "pricedTokens", "requests", "sessionKeys", "tokens"
        ], count: 2))
        XCTAssertTrue(rows[0]["cost"] is NSNull)
        XCTAssertEqual(rows[1]["cost"] as? Double, 0.1)
        XCTAssertEqual(rows[0]["sessionKeys"] as? [String], ["claude:a", "claude:b", "claude:c", "claude:d"])
        XCTAssertEqual(rows[0]["hourStart"] as? String, "2026-12-27T15:00:00.000Z")
    }

    func testUnknownTimeZoneIsAUsageError() async {
        do {
            _ = try await UsageCommand.run(json: true, timezone: "Not/AZone", environment: [:], home: FileManager.default.temporaryDirectory)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? CLIError, .usage("Unknown time zone: Not/AZone"))
        }
    }

    func testCollectsThroughTheEngine() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let engine = root.appendingPathComponent("engine/target/release/crossbar-engine")
        guard FileManager.default.isExecutableFile(atPath: engine.path) else {
            if ProcessInfo.processInfo.environment["CROSSBAR_REQUIRE_ENGINE"] == "1" {
                return XCTFail("engine not built at \(engine.path)")
            }
            throw XCTSkip("engine not built")
        }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("crossbar-cli-usage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let claude = """
        {"type":"assistant","timestamp":"2026-11-01T15:00:00.000Z","requestId":"req_1","message":{"id":"msg_1","model":"claude-opus-5-5","usage":{"input_tokens":10,"cache_read_input_tokens":2000,"cache_creation_input_tokens":300,"output_tokens":50}}}
        {"type":"assistant","timestamp":"2026-11-01T15:00:01.000Z","requestId":"req_1","message":{"id":"msg_1","model":"claude-opus-5-5","usage":{"input_tokens":10,"cache_read_input_tokens":2000,"cache_creation_input_tokens":300,"output_tokens":120}}}
        """
        let file = home.appendingPathComponent(".claude/projects/p/a.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try claude.write(to: file, atomically: true, encoding: .utf8)
        let environment = ["CROSSBAR_ENGINE": engine.path]

        let output = try await UsageCommand.run(json: true, timezone: "Asia/Seoul", environment: environment, home: home)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        XCTAssertEqual(object["timeZone"] as? String, "Asia/Seoul")
        let rows = try XCTUnwrap(object["rows"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0]["date"] as? String, "2026-11-02")
        XCTAssertEqual(rows[0]["requests"] as? Int, 1)
        XCTAssertEqual((rows[0]["tokens"] as? [String: Int])?["output"], 120)

        let summary = try await UsageCommand.run(json: false, timezone: "UTC", environment: environment, home: home)
        XCTAssertTrue(summary.contains("events 1, skipped 0"), summary)
        XCTAssertTrue(summary.contains("claude: 1 requests"), summary)
    }
}

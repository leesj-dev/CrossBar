import XCTest
@testable import CrossBarCLI

final class CLIArgumentsTests: XCTestCase {
    func testParsesNoProviderWhenNoneIsGiven() throws {
        XCTAssertNil(try CLIArguments.parse([]).providerID)
    }

    func testParsesHelpAndVersionFlags() throws {
        XCTAssertTrue(try CLIArguments.parse(["-h"]).showHelp)
        XCTAssertTrue(try CLIArguments.parse(["--help"]).showHelp)
        XCTAssertTrue(try CLIArguments.parse(["-v"]).showVersion)
        XCTAssertTrue(try CLIArguments.parse(["--version"]).showVersion)
    }

    func testAcceptsZeroSevensForceFlag() throws {
        XCTAssertEqual(try CLIArguments.parse(["--force", "Codex"]), CLIArguments(providerID: "codex", force: true))
    }

    func testRejectsUnknownOptionsAndMultipleProviders() {
        XCTAssertThrowsError(try CLIArguments.parse(["--json"]))
        XCTAssertThrowsError(try CLIArguments.parse(["claude", "codex"]))
    }
}

final class ImportHistoryArgumentsTests: XCTestCase {
    func testParsesImportHistory() throws {
        XCTAssertEqual(
            try CLIArguments.parse(["import-history", "--from", "Old/sessions.db", "--accounts", "accounts.json"]),
            CLIArguments(importHistory: true, from: "Old/sessions.db", accountsFile: "accounts.json"))
        XCTAssertEqual(
            try CLIArguments.parse(["import-history", "--dry-run", "--accounts", "a", "--from", "b"]),
            CLIArguments(importHistory: true, from: "b", accountsFile: "a", dryRun: true))
        XCTAssertTrue(try CLIArguments.parse(["import-history", "--help"]).showHelp)
    }

    func testRejectsBadImportHistoryArguments() {
        for arguments in [
            [], ["--from", "a"], ["--accounts", "a"], ["--from"], ["--from", "--accounts", "a"], ["--from", "", "--accounts", "a"],
            ["--from", "a", "--accounts", "b", "c"], ["--from", "a", "--accounts", "b", "--force"]
        ] {
            XCTAssertThrowsError(try CLIArguments.parse(["import-history"] + arguments), "\(arguments)")
        }
    }
}

final class UsageCommandTests: XCTestCase {
    func testParsesUsageOptions() throws {
        XCTAssertEqual(try CLIArguments.parse(["usage"]), CLIArguments(usage: true))
        XCTAssertEqual(try CLIArguments.parse(["usage", "--json"]), CLIArguments(usage: true, json: true))
        XCTAssertEqual(
            try CLIArguments.parse(["usage", "--json", "--timezone", "Asia/Seoul"]),
            CLIArguments(usage: true, json: true, timezone: "Asia/Seoul"))
    }

    func testRejectsBadUsageArguments() {
        XCTAssertThrowsError(try CLIArguments.parse(["usage", "--timezone"]))
        XCTAssertThrowsError(try CLIArguments.parse(["usage", "--timezone", "--json"]))
        XCTAssertThrowsError(try CLIArguments.parse(["usage", "claude"]))
        XCTAssertThrowsError(try CLIArguments.parse(["usage", "--force"]))
    }

    func testUnknownTimeZoneIsAUsageError() async {
        do {
            _ = try await UsageCommand.run(json: true, timezone: "Not/AZone", environment: [:], home: FileManager.default.temporaryDirectory)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? CLIError, .usage("Unknown time zone: Not/AZone"))
        }
    }

    /// Through the real engine; skipped until script/build_engine.sh has built it.
    func testCollectsThroughTheEngine() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let engine = root.appendingPathComponent("engine/target/release/crossbar-engine")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: engine.path), "engine not built")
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
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.stdout.utf8)) as? [String: Any])
        XCTAssertEqual(object["timeZone"] as? String, "Asia/Seoul")
        let rows = try XCTUnwrap(object["rows"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0]["date"] as? String, "2026-11-02")
        XCTAssertEqual(rows[0]["requests"] as? Int, 1)
        XCTAssertEqual((rows[0]["tokens"] as? [String: Int])?["output"], 120)

        let summary = try await UsageCommand.run(json: false, timezone: "UTC", environment: environment, home: home)
        XCTAssertTrue(summary.stdout.contains("events 1, skipped 0"), summary.stdout)
        XCTAssertTrue(summary.stdout.contains("claude: 1 requests"), summary.stdout)
    }
}

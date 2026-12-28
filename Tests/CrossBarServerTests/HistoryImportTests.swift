import Foundation
import XCTest
@testable import CrossBarServer

private let mac = "5f0c0b52-3c1e-4a0e-9d57-0d5c1c1f2a10"

final class HistoryImportTests: XCTestCase {
    private struct Files {
        var data, from, accounts: URL
    }

    private func create(_ file: URL, _ sql: String) throws -> SQLite {
        try Data().write(to: file)
        let connection = try SQLite(path: file.path)
        try connection.script(sql)
        return connection
    }

    /// A data folder, a small agentsview file and an accounts file that knows one of its two accounts.
    private func files(plan: Bool) throws -> Files {
        let folder = try temporaryFolder()
        let from = folder.appendingPathComponent("sessions.db")
        _ = try create(from, """
            CREATE TABLE plan_limit_accounts(account_id TEXT PRIMARY KEY, display_name TEXT NOT NULL);
            INSERT INTO plan_limit_accounts VALUES ('codex@old', 'Old');
            CREATE TABLE plan_limit_samples(
              account_id TEXT NOT NULL, resource_key TEXT NOT NULL, fetched_at TEXT NOT NULL, used REAL,
              limit_value REAL, resets_at TEXT, window_seconds INTEGER \(plan ? ", plan TEXT DEFAULT 'Pro'" : ""),
              PRIMARY KEY (account_id, resource_key, fetched_at)) WITHOUT ROWID;
            INSERT INTO plan_limit_samples(account_id, resource_key, fetched_at, used, limit_value, resets_at, window_seconds) VALUES
              ('claude@1', 'weekly', '2026-12-20T10:00:00.900Z', 10, 100, '2026-12-25T00:00:00.000Z', 604800),
              ('claude@1', 'weekly', '2026-12-20T11:00:00.000Z', 11, 100, '', 0),
              ('claude@1', 'spend', '2026-12-20T11:00:00.000Z', 11, NULL, NULL, NULL),
              ('claude@1', 'none', '2026-12-20T11:00:00.000Z', NULL, 100, NULL, NULL),
              ('codex@old', 'weekly', '2026-12-19T10:00:00.000Z', 1, 100, NULL, NULL),
              ('codex@old', 'weekly', '2026-12-20T10:00:00.000Z', 2, 100, NULL, NULL);
            """)
        let accounts = folder.appendingPathComponent("accounts.json")
        try write("""
            {"schema":"crossbar.accounts.v1","mac":"\(mac.uppercased())","apps":[],
             "accounts":{"claude@1":{"provider":"claude","name":"Work","key":"claude:0123456789abcdef"},
                         "codex@old":{"provider":"codex","name":"Old"}}}
            """, to: accounts)
        return Files(data: folder.appendingPathComponent("Server"), from: from, accounts: accounts)
    }

    private func write(_ text: String, to file: URL) throws { try Data(text.utf8).write(to: file) }

    @discardableResult
    private func run(_ files: Files, dryRun: Bool = false) throws -> String {
        try HistoryImport.run(dataFolder: files.data, from: files.from, accounts: files.accounts, dryRun: dryRun)
    }

    private func refusal(_ files: Files, file: StaticString = #filePath, line: UInt = #line) -> HistoryImportError? {
        var found: HistoryImportError?
        XCTAssertThrowsError(try run(files), file: file, line: line) { found = $0 as? HistoryImportError }
        return found
    }

    private func weekly(_ files: Files, _ account: String) throws -> [Sample] {
        try Database(folder: files.data).samples(account: account, resource: "weekly", from: 0, to: .max)
    }

    func testReadingsAreCopiedOnce() throws {
        let files = try files(plan: true)
        try run(files, dryRun: true)
        XCTAssertEqual(try weekly(files, "claude:0123456789abcdef"), [], "a dry run adds nothing")
        try run(files)
        try run(files)
        func reading(_ at: String, _ used: Double, _ resetsAt: Int?, _ windowSeconds: Int?) -> Sample {
            Sample(fetchedAt: t(at), used: used, limit: 100, resetsAt: resetsAt, windowSeconds: windowSeconds, plan: "Pro")
        }
        XCTAssertEqual(try weekly(files, "claude:0123456789abcdef"), [
            reading("2026-12-20T10:00Z", 10, t("2026-12-25T00:00Z"), 604_800),
            reading("2026-12-20T11:00Z", 11, nil, nil),
        ])
        XCTAssertEqual(try weekly(files, "codex:legacy-codex@old").count, 2)
        let macs = try Database(folder: files.data).connection.first("SELECT group_concat(DISTINCT mac) FROM series") { try $0.text(0) }
        XCTAssertEqual(macs, mac)
    }

    func testTheSummaryCountsRowsAndNamesUnknownAccounts() throws {
        let files = try files(plan: true)
        let source = try SQLite(path: files.from.path)
        let database = try Database.inMemory()
        let keys = ["claude@1": "claude:a"]
        let first = try HistoryImport.copy(from: source, into: database, keys: keys, mac: mac)
        XCTAssertEqual(
            first.description,
            "6 rows read, 4 added, 0 already there, 2 skipped\n"
                + "no account in CrossBar for codex@old (Old), last read 2026-12-20T10:00:00Z")
        let second = try HistoryImport.copy(from: source, into: database, keys: keys, mac: mac)
        XCTAssertEqual([second.added, second.present, second.skipped], [0, 4, 2])
    }

    func testAnOlderFileHasNoPlans() throws {
        let files = try files(plan: false)
        try run(files)
        let samples = try weekly(files, "claude:0123456789abcdef")
        XCTAssertEqual(samples.count, 2)
        XCTAssertTrue(samples.allSatisfy { $0.plan == nil })
    }

    func testAnImportKeepsWhatCrossBarRecorded() throws {
        let files = try files(plan: true)
        let own = sample("2026-12-20T10:00Z", 9)
        try autoreleasepool {
            try DataFolder.prepare(files.data)
            try Database(folder: files.data).store(
                account: "claude:0123456789abcdef", resource: "weekly", mac: mac, own, onConflict: .update)
        }
        try run(files)
        XCTAssertEqual(try weekly(files, "claude:0123456789abcdef").first, own)
    }

    func testBadInputIsRefused() throws {
        var files = try files(plan: true)
        try DataFolder.prepare(files.data)
        let lock = try XCTUnwrap(DataFolder.lock(files.data))
        XCTAssertEqual(refusal(files)?.message, "Quit CrossBar first.")
        close(lock)

        let good = files
        files.from = good.from.deletingLastPathComponent().appendingPathComponent("other.db")
        XCTAssertTrue(refusal(files)?.message.hasPrefix("Can't open the agentsview file: ") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.from.path))
        _ = try create(files.from, "CREATE TABLE other(x)")
        XCTAssertEqual(refusal(files)?.message, "This file has no limit history.")
        try write("not a database, but long enough to have a header", to: files.from)
        XCTAssertTrue(refusal(files)?.message.hasPrefix("Can't read the agentsview file: ") == true)

        for text in ["{}", #"{"schema":"other","mac":"","accounts":{}}"#, #"{"schema":"crossbar.accounts.v1","accounts":{}}"#] {
            try write(text, to: good.accounts)
            XCTAssertTrue(refusal(good)?.message.hasPrefix("The accounts file ") == true, text)
        }
        try FileManager.default.removeItem(at: good.accounts)
        XCTAssertEqual(refusal(good)?.message, "Can't read the accounts file.")
    }

    func testAnImportWhileAgentsviewAndThenCrossBarRun() throws {
        let folder = try temporaryFolder()
        let from = folder.appendingPathComponent("sessions.db")
        let agentsview = try create(from, """
            PRAGMA journal_mode=WAL;
            CREATE TABLE plan_limit_samples(account_id, resource_key, fetched_at, used, limit_value, resets_at, window_seconds);
            INSERT INTO plan_limit_samples VALUES ('claude@1', 'weekly', '2026-12-20T10:00:00.000Z', 10, 100, NULL, 604800);
            """)
        let accounts = folder.appendingPathComponent("accounts.json")
        try write(#"{"schema":"crossbar.accounts.v1","mac":"\#(mac)","accounts":{"claude@1":{"key":"claude:a"}}}"#, to: accounts)
        let files = Files(data: folder.appendingPathComponent("Server"), from: from, accounts: accounts)
        // The first one is a dry run, while agentsview has its file open.
        for (dryRun, added) in [(true, 1), (false, 1), (false, 0)] {
            let output = try run(files, dryRun: dryRun)
            let expected = "1 rows read, \(added) added, \(1 - added) already there, 0 skipped\n"
            XCTAssertTrue((output + "\n").hasPrefix(expected), output)
            XCTAssertEqual(output.hasSuffix("\nThis was a dry run. Nothing was changed."), dryRun, output)
        }
        // As a running server does.
        let lock = try XCTUnwrap(DataFolder.lock(files.data))
        XCTAssertEqual(refusal(files)?.message, "Quit CrossBar first.")
        close(lock)
        withExtendedLifetime(agentsview) {}
    }
}

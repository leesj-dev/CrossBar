import Foundation
import os
import SQLite3
import XCTest
@testable import CrossBarSessions

final class AdditionalSessionCatalogTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("crossbar-sessions-extra-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testLoadsAntigravityTopLevelSessionsAndSkipsSubagents() throws {
        let geminiHome = tempDir.appendingPathComponent(".gemini", isDirectory: true)
        let agDir = geminiHome.appendingPathComponent("antigravity", isDirectory: true)
        try FileManager.default.createDirectory(at: agDir, withIntermediateDirectories: true)
        let dbURL = agDir.appendingPathComponent("conversation_summaries.db")

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        CREATE TABLE conversation_summaries (
            conversation_id TEXT PRIMARY KEY,
            title TEXT NOT NULL DEFAULT '',
            preview TEXT NOT NULL DEFAULT '',
            last_modified_time DATETIME NOT NULL,
            workspace_uris TEXT NOT NULL DEFAULT '',
            status TEXT NOT NULL DEFAULT '',
            parent_conversation_id TEXT NOT NULL DEFAULT '',
            nesting_depth INTEGER NOT NULL DEFAULT 0,
            not_fully_idle NUMERIC NOT NULL DEFAULT 0,
            agent_name TEXT NOT NULL DEFAULT ''
        );
        INSERT INTO conversation_summaries VALUES
            ('conv-1', 'Fix Menu Bar', 'preview text', '2026-11-21 16:59:04.000000+00:00', '["file:///Users/dev/CrossBar"]', 'CASCADE_RUN_STATUS_RUNNING', '', 0, 1, ''),
            ('conv-sub', '', 'subagent', '2026-11-21 16:59:05.000000+00:00', '["file:///Users/dev/CrossBar"]', 'CASCADE_RUN_STATUS_IDLE', 'conv-1', 1, 0, 'research'),
            ('conv-workflow', '', 'workflow agent', '2026-11-21 16:59:06.000000+00:00', '["file:///Users/dev/CrossBar"]', 'CASCADE_RUN_STATUS_IDLE', '', 0, 0, 'self'),
            ('conv-2', '', 'First line of preview\nSecond line', '2026-11-20 10:00:00+00:00', '[]', 'CASCADE_RUN_STATUS_IDLE', '', 0, 0, '');
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)

        let sources = SessionCatalogSources(
            desktopSessionsRoot: tempDir.appendingPathComponent("none-desktop"),
            claudeConfigDir: tempDir.appendingPathComponent("none-claude"),
            codexHome: tempDir.appendingPathComponent("none-codex"),
            geminiHome: geminiHome
        )
        let sessions = SessionCatalog(sources: sources).all()
        XCTAssertEqual(sessions.map(\.sessionID), ["conv-1", "conv-2"])
        XCTAssertEqual(sessions[0].tool, .antigravity)
        XCTAssertEqual(sessions[0].title, "Fix Menu Bar")
        XCTAssertEqual(sessions[0].projectPath, "/Users/dev/CrossBar")
        XCTAssertTrue(sessions[0].isRunning)
        XCTAssertEqual(sessions[0].resumeCommand, "open -a Antigravity '/Users/dev/CrossBar'")

        XCTAssertEqual(sessions[1].title, "First line of preview")
        XCTAssertNil(sessions[1].projectPath)
        XCTAssertFalse(sessions[1].isRunning)
    }

    func testLoadsCopilotOpenCodeAndGrokSessions() throws {
        // Copilot
        let copilotRoot = tempDir.appendingPathComponent("copilot", isDirectory: true)
        let wsDir = copilotRoot.appendingPathComponent("abc123", isDirectory: true)
        let chatDir = wsDir.appendingPathComponent("chatSessions", isDirectory: true)
        try FileManager.default.createDirectory(at: chatDir, withIntermediateDirectories: true)
        try Data(#"{"folder":"file:///Users/dev/MyRepo"}"#.utf8).write(to: wsDir.appendingPathComponent("workspace.json"))
        try Data(#"{"sessionId":"cp-1","customTitle":"Refactor parser","requests":[]}"#.utf8)
            .write(to: chatDir.appendingPathComponent("cp-1.json"))

        // OpenCode
        let opencodeRoot = tempDir.appendingPathComponent("opencode", isDirectory: true)
        try FileManager.default.createDirectory(at: opencodeRoot, withIntermediateDirectories: true)
        let ocDB = opencodeRoot.appendingPathComponent("opencode.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(ocDB.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, """
        CREATE TABLE session (id TEXT PRIMARY KEY, title TEXT, directory TEXT, time_updated INTEGER, parent_id TEXT);
        INSERT INTO session VALUES ('oc-1', 'Debug SQLite', '/Users/dev/App', 1795000100000, NULL);
        INSERT INTO session VALUES ('oc-child', 'Child task', '/Users/dev/App', 1795000200000, 'oc-1');
        """, nil, nil, nil), SQLITE_OK)

        // Grok
        let grokRoot = tempDir.appendingPathComponent("grok", isDirectory: true)
        try FileManager.default.createDirectory(at: grokRoot, withIntermediateDirectories: true)
        try Data(#"{"cwd":"/Users/dev/GrokProj","title":"Investigate crash"}"#.utf8)
            .write(to: grokRoot.appendingPathComponent("gk-1.jsonl"))

        let sources = SessionCatalogSources(
            desktopSessionsRoot: tempDir.appendingPathComponent("none-desktop"),
            claudeConfigDir: tempDir.appendingPathComponent("none-claude"),
            codexHome: tempDir.appendingPathComponent("none-codex"),
            copilotWorkspaceStorage: copilotRoot,
            opencodeDataDir: opencodeRoot,
            grokSessionsRoot: grokRoot
        )
        let sessions = SessionCatalog(sources: sources).all()
        let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.sessionID, $0) })

        let cp = try XCTUnwrap(byID["cp-1"])
        XCTAssertEqual(cp.tool, .copilot)
        XCTAssertEqual(cp.title, "Refactor parser")
        XCTAssertEqual(cp.projectPath, "/Users/dev/MyRepo")

        let oc = try XCTUnwrap(byID["oc-1"])
        XCTAssertEqual(oc.tool, .opencode)
        XCTAssertEqual(oc.title, "Debug SQLite")
        XCTAssertEqual(oc.projectPath, "/Users/dev/App")
        XCTAssertNil(byID["oc-child"])

        let gk = try XCTUnwrap(byID["gk-1"])
        XCTAssertEqual(gk.tool, .grok)
        XCTAssertEqual(gk.title, "Investigate crash")
        XCTAssertEqual(gk.projectPath, "/Users/dev/GrokProj")
    }

    /// A database that can't be read isn't one without sessions.
    func testADatabaseThatCannotBeReadKeepsItsSessions() throws {
        let file = tempDir.appendingPathComponent("opencode.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, """
        CREATE TABLE session (id TEXT PRIMARY KEY, title TEXT, time_updated INTEGER);
        INSERT INTO session VALUES ('a', 'A', 1795000100000), ('b', 'B', 1795000200000);
        """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let good = try Data(contentsOf: file)
        let logged = OSAllocatedUnfairLock(initialState: 0)
        let missing = tempDir.appendingPathComponent("none")
        let catalog = SessionCatalog(
            sources: SessionCatalogSources(
                desktopSessionsRoot: missing, claudeConfigDir: missing, codexHome: missing, opencodeDataDir: tempDir),
            log: { _ in logged.withLock { $0 += 1 } })
        XCTAssertEqual(catalog.all().map(\.sessionID), ["b", "a"])

        for _ in 0..<2 {
            try Data(repeating: 7, count: good.count).write(to: file)
            XCTAssertEqual(catalog.all().map(\.sessionID), ["b", "a"])
        }
        XCTAssertEqual(logged.withLock { $0 }, 1)
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(catalog.all(), [])
    }

    func testALockedDatabaseIsNotOneWithoutTheTable() throws {
        let file = tempDir.appendingPathComponent("opencode.db")
        var writer: OpaquePointer?
        var reader: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &writer), SQLITE_OK)
        XCTAssertEqual(sqlite3_open(file.path, &reader), SQLITE_OK)
        defer {
            sqlite3_close(writer)
            sqlite3_close(reader)
        }
        XCTAssertEqual(sqlite3_exec(writer, "CREATE TABLE session (id TEXT); BEGIN EXCLUSIVE", nil, nil, nil), SQLITE_OK)
        XCTAssertThrowsError(try SQLiteSnapshotReader.columnNames(in: XCTUnwrap(reader), table: "session"))
        XCTAssertEqual(sqlite3_exec(writer, "COMMIT", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(try SQLiteSnapshotReader.columnNames(in: XCTUnwrap(reader), table: "session"), ["id"])
    }

    func testASessionDeletedBeforeItsPageIsLeftOut() throws {
        let copilot = tempDir.appendingPathComponent("copilot/abc/chatSessions", isDirectory: true)
        let grok = tempDir.appendingPathComponent("grok", isDirectory: true)
        for folder in [copilot, grok] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let files = [copilot.appendingPathComponent("c.json"), grok.appendingPathComponent("g.jsonl")]
        for file in files { try Data("{}".utf8).write(to: file) }
        let missing = tempDir.appendingPathComponent("none")
        let catalog = SessionCatalog(sources: SessionCatalogSources(
            desktopSessionsRoot: missing, claudeConfigDir: missing, codexHome: missing,
            copilotWorkspaceStorage: tempDir.appendingPathComponent("copilot"), grokSessionsRoot: grok))
        XCTAssertEqual(catalog.all().count, 2)
        var listing = catalog.listing()
        for file in files { try FileManager.default.removeItem(at: file) }
        XCTAssertEqual(listing.next(10), [])
    }

    func testAFileThatCouldNotBeReadIsReadAgain() throws {
        let file = tempDir.appendingPathComponent("file")
        try Data().write(to: file)
        let cache = FileCache<String>()
        XCTAssertNil(cache.parsed(file) { _ in throw StopReading() }.record)
        XCTAssertEqual(cache.parsed(file) { _ in "read" }.record, "read")
        XCTAssertEqual(cache.parsed(file) { _ in "again" }.record, "read")
    }
}

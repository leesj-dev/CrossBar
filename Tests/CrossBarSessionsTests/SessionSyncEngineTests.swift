import XCTest
@testable import CrossBarSessions

final class SessionSyncEngineTests: XCTestCase {
    // Same ids as the original tool's tests, so key order (a, b, c) matches.
    private let acctA = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", orgA = "a0a0a0a0-a0a0-4a0a-8a0a-a0a0a0a0a0a0"
    private let acctB = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", orgB = "b0b0b0b0-b0b0-4b0b-8b0b-b0b0b0b0b0b0"
    private let acctC = "cccccccc-cccc-4ccc-8ccc-cccccccccccc", orgC = "c0c0c0c0-c0c0-4c0c-8c0c-c0c0c0c0c0c0"
    private var keyA: String { "\(acctA)/\(orgA)" }
    private var keyB: String { "\(acctB)/\(orgB)" }
    private var keyC: String { "\(acctC)/\(orgC)" }

    private var base: URL!
    private var paths: SessionSyncPaths!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        base = fm.temporaryDirectory.appendingPathComponent("crossbar-sync-\(UUID().uuidString)", isDirectory: true)
        paths = SessionSyncPaths(sessionsRoot: base.appendingPathComponent("claude-code-sessions"),
                                 mainLog: base.appendingPathComponent("logs/main.log"),
                                 stateDir: base.appendingPathComponent("state"))
        try fm.createDirectory(at: paths.sessionsRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: paths.mainLog.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    override func tearDown() {
        _ = chflags(paths.stateDir.path, 0)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir(keyB).path)
        try? fm.removeItem(at: base)
    }

    // MARK: marked completed

    private let waiting = "{\"status_category\":\"blocked\",\"status_detail\":\"needs you\"}"

    private func category(_ key: String, _ id: String) throws -> String? {
        (try object(key, id)["postTurnSummary"] as? [String: Any])?["status_category"] as? String
    }

    /// Stands in for Claude's local storage: the marks, or nothing once an account change emptied it.
    private func store(_ marks: [String: Int]?) throws {
        paths.localStorage = base.appendingPathComponent("leveldb")
        try fm.createDirectory(at: paths.localStorage!, withIntermediateDirectories: true)
        let acked = marks?.map { "\"\($0.key)\":\($0.value)" }.joined(separator: ",")
        let value = acked.map { [UInt8(1)] + Array("{\"state\":{\"ackedAt\":{\($0)}},\"version\":0}".utf8) }
        try LevelDBFixture.log([(ClaudeAcknowledgements.key, value)])
            .write(to: paths.localStorage!.appendingPathComponent("000001.log"))
    }

    func test_listOnlyChangeTakesBackupBeforeWriting() async throws {
        let name = "scheduled-tasks.json"
        try Data(#"{"scheduledTasks":[{"id":"t"}]}"#.utf8).write(to: makeFolder(keyA).appendingPathComponent(name))
        let empty = Data(#"{"scheduledTasks":[]}"#.utf8)
        try empty.write(to: makeFolder(keyB).appendingPathComponent(name))
        let result = await engine().runPass()
        XCTAssertEqual(result.changed, 1)
        let stamp = try XCTUnwrap(result.backup)
        XCTAssertEqual(try SyncState.load(paths).firstBackup, stamp)
        let backup = paths.backupsDir.appendingPathComponent(stamp).appendingPathComponent(keyB).appendingPathComponent(name)
        XCTAssertEqual(try Data(contentsOf: backup), empty)
    }

    func test_backupFailureStopsListCreation() async throws {
        let path = "backlog/tasks.json"
        let source = try makeFolder(keyA).appendingPathComponent(path)
        try fm.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"version":1,"items":[{"id":"t"}]}"#.utf8).write(to: source)
        try makeFolder(keyB)
        try fm.createDirectory(at: paths.stateDir, withIntermediateDirectories: true)
        try Data().write(to: paths.backupsDir)
        let result = await engine().runPass()
        XCTAssertNotNil(result.abort)
        XCTAssertFalse(fm.fileExists(atPath: dir(keyB).appendingPathComponent(path).path))
        XCTAssertFalse(fm.fileExists(atPath: paths.stateFile.path))
    }

    /// Equal times make the first folder the winner, so its own rewrite comes before the others are read from it.
    func test_rewritingTheWinnerDoesNotSkipTheOtherFolders() async throws {
        let time = Date(timeIntervalSince1970: 1_700_000_000)
        try write(keyA, sid(1))
        try write(keyB, sid(1), archived: true)
        for key in [keyA, keyB] { try fm.setAttributes([.modificationDate: time], ofItemAtPath: file(key, sid(1)).path) }
        try makeFolder(keyC)
        let result = await engine().runPass()
        XCTAssertEqual(result.notes, [])
        XCTAssertEqual(try isArchived(keyA, sid(1)), true)
        XCTAssertEqual(try isArchived(keyC, sid(1)), true)
    }

    func test_archiveListLeavesOutWhatCouldNotBeWritten() throws {
        try write(keyA, sid(1), archived: true)
        try write(keyA, sid(2), archived: true)
        try write(keyB, sid(2))
        let list = dir(keyB).appendingPathComponent(SessionScanner.hintFile)
        try Data(#"{"v":1,"archived":[]}"#.utf8).write(to: list)
        let scan = try SessionScanner.scan(root: paths.sessionsRoot)
        // Claude rewrites one record and creates the other between the scan and the writes.
        try write(keyB, sid(1))
        try write(keyB, sid(2), title: "changed by Claude")
        let results = SyncApplier.apply([
            .create(folder: keyB, id: sid(1), from: keyA, patch: RecordPatch()),
            .overwrite(folder: keyB, id: sid(2), from: keyA, patch: RecordPatch()),
            .hint(folder: keyB, ids: [sid(1), sid(2)])
        ], scan: scan, paths: paths, stamp: "s")
        XCTAssertEqual(results.skipped.map(\.reason), ["appeared-since-scan", "changed-since-scan"])
        XCTAssertEqual(SessionScanner.readHint(dir(keyB)).ids, [])
    }

    func test_stateOfANewerVersionIsLeftAloneAndNothingIsSynced() async throws {
        try write(keyA, sid(1))
        try makeFolder(keyB)
        try fm.createDirectory(at: paths.stateDir, withIntermediateDirectories: true)
        for state in [#"{"version":2,"known":{},"future":true}"#, #"{"version":2,"known":["another shape"]}"#] {
            try Data(state.utf8).write(to: paths.stateFile)
            let result = await engine().runPass()
            XCTAssertNotNil(result.abort)
            XCTAssertTrue(result.needsUpdate)
            XCTAssertEqual(try? String(contentsOf: paths.stateFile, encoding: .utf8), state)
            XCTAssertFalse(has(keyB, sid(1)))
        }
    }

    func test_claudeStartedDuringBackupProtectsTheOpenFolder() async throws {
        try write(keyA, sid(1), title: "new", activity: 200)
        try write(keyB, sid(1), title: "old", activity: 100)
        try writeLog(acctB, orgB)
        let backups = paths.backupsDir
        let e = SessionSyncEngine(paths: paths, isClaudeRunning: { FileManager.default.fileExists(atPath: backups.path) })
        let result = await e.runPass()
        XCTAssertTrue(result.running)
        XCTAssertEqual(result.deferred, 1)
        XCTAssertEqual(try title(keyB, sid(1)), "old")
    }

    func test_claudeStartedDuringALaterPassProtectsTheOpenFolder() async throws {
        try write(keyA, sid(1), title: "old", activity: 100)
        try makeFolder(keyB)
        try writeLog(acctB, orgB)
        let calls = Counter()
        let e = SessionSyncEngine(paths: paths, isClaudeRunning: { calls.next() > 3 })
        let first = await e.runPass()
        XCTAssertNotNil(first.backup)
        try write(keyA, sid(1), title: "new", activity: 200)
        let second = await e.runPass()
        XCTAssertTrue(second.running)
        XCTAssertEqual(second.deferred, 1)
        XCTAssertEqual(try title(keyB, sid(1)), "old")
    }

    func test_archiveListChangedSinceTheScanIsKept() throws {
        let list = try makeFolder(keyA).appendingPathComponent(SessionScanner.hintFile)
        try Data(#"{"v":1,"archived":[]}"#.utf8).write(to: list)
        let folder = try XCTUnwrap(SessionScanner.scan(root: paths.sessionsRoot).folders.first)
        let changed = Data(#"{"v":2,"archived":{}}"#.utf8)
        let reason = try SyncApplier.applyOne(
            .hint(folder: keyA, ids: [sid(1)]), byKey: [keyA: folder], paths: paths, stamp: "s",
            afterStaging: { try changed.write(to: list) })
        XCTAssertEqual(reason, "changed-since-scan")
        XCTAssertEqual(try Data(contentsOf: list), changed)
    }

    func test_aCompletedMarkOutlivesClaudeForgettingIt() async throws {
        try write(keyA, sid(1), extra: ["postTurnSummary": waiting])
        try write(keyB, sid(1), extra: ["postTurnSummary": waiting])
        try writeLog(acctA, orgA)
        try store([sid(1): 1000])
        let engine = SessionSyncEngine(paths: paths, isClaudeRunning: { true })
        let noticed = await engine.noteAcknowledgements()
        XCTAssertTrue(noticed)

        try store(nil) // the account changes before a pass has run
        _ = await engine.runPass()

        XCTAssertEqual(try category(keyB, sid(1)), "completed")
        XCTAssertEqual(try category(keyA, sid(1)), "blocked", "the open account is left to Claude")
        try writeLog(acctB, orgB)
        _ = await engine.runPass()
        XCTAssertEqual(try category(keyA, sid(1)), "completed")
        XCTAssertEqual(try SyncState.load(paths).acknowledged, [sid(1): 1000])
    }

    func test_anArchiveAndACompletedMarkAreWrittenTogetherAndOnce() async throws {
        try write(keyA, sid(1), archived: true, extra: ["postTurnSummary": waiting])
        try write(keyB, sid(1), extra: ["postTurnSummary": waiting])
        try store([sid(1): 1000])
        let engine = SessionSyncEngine(paths: paths, isClaudeRunning: { false })
        _ = await engine.runPass()
        for key in [keyA, keyB] {
            XCTAssertEqual(try object(key, sid(1))["isArchived"] as? Bool, true)
            XCTAssertEqual(try category(key, sid(1)), "completed")
        }
        let second = await engine.runPass()
        XCTAssertEqual(second.changed, 0)
        XCTAssertEqual(second.notes, [])
    }

    func test_aMarkDoesNotCoverWorkThatCameAfterIt() async throws {
        try write(keyA, sid(1), activity: 2000, extra: ["postTurnSummary": waiting])
        try write(keyB, sid(1), activity: 2000, extra: ["postTurnSummary": waiting])
        try store([sid(1): 1999])
        _ = await SessionSyncEngine(paths: paths, isClaudeRunning: { false }).runPass()
        XCTAssertEqual(try category(keyA, sid(1)), "blocked")
        XCTAssertEqual(try category(keyB, sid(1)), "blocked")
    }

    /// Claude dates the mark by the end of the last turn, a moment before the record's last activity.
    func test_aMarkIsComparedWithTheEndOfTheLastTurn() async throws {
        let ended = ["postTurnSummary": waiting, "lastTurnEdgeAt": "1998"]
        let laterElsewhere = ended.merging(["workedElsewhereAt": "1999"]) { $1 }
        for key in [keyA, keyB] {
            try write(key, sid(1), activity: 2000, extra: ended)
            try write(key, sid(2), activity: 2000, extra: ended)
            try write(key, sid(3), activity: 2000, extra: laterElsewhere)
        }
        try store([sid(1): 1998, sid(2): 1997, sid(3): 1998])
        _ = await SessionSyncEngine(paths: paths, isClaudeRunning: { false }).runPass()
        for key in [keyA, keyB] {
            XCTAssertEqual(try category(key, sid(1)), "completed")
            XCTAssertEqual(try category(key, sid(2)), "blocked", "a turn ended after the mark")
            XCTAssertEqual(try category(key, sid(3)), "blocked", "work elsewhere came after the mark")
        }
    }

    func test_aMarkOnASessionThatStoppedWithAnErrorIsKept() async throws {
        let failed = ["error": "\"overloaded\"", "errorAt": "1500", "errorCategory": "\"api\""]
        for key in [keyA, keyB] {
            try write(key, sid(1), extra: failed)
            try write(key, sid(2), extra: failed)
        }
        try store([sid(1): 1500, sid(2): 1499])
        _ = await SessionSyncEngine(paths: paths, isClaudeRunning: { false }).runPass()
        for key in [keyA, keyB] {
            XCTAssertNil(try object(key, sid(1))["error"])
            XCTAssertNil(try object(key, sid(1))["errorCategory"])
            XCTAssertEqual(try title(key, sid(1)), sid(1))
            XCTAssertNotNil(try object(key, sid(2))["error"], "it failed again after the mark")
        }
    }

    // MARK: helpers

    private func sid(_ n: Int) -> String {
        let d = String(n)
        let r = { (k: Int) in String(repeating: d, count: k) }
        return "local_\(r(8))-\(r(4))-4\(r(3))-8\(r(3))-\(r(12))"
    }

    private func dir(_ key: String) -> URL { paths.sessionsRoot.appendingPathComponent(key, isDirectory: true) }

    @discardableResult
    private func makeFolder(_ key: String) throws -> URL {
        try fm.createDirectory(at: dir(key), withIntermediateDirectories: true)
        return dir(key)
    }

    private func json(_ id: String, _ fields: [String: String] = [:], archived: Bool = false, activity: Int = 1000) -> Data {
        var s = "{\"sessionId\":\"\(id)\",\"cliSessionId\":\"cli-\(id)\",\"lastActivityAt\":\(activity),\"title\":\"\(fields["title"] ?? id)\""
        for (k, v) in fields.sorted(by: { $0.key < $1.key }) where k != "title" { s += ",\"\(k)\":\(v)" }
        return Data((s + ",\"isArchived\":\(archived)}").utf8)
    }

    @discardableResult
    private func write(_ key: String, _ id: String, title: String? = nil, archived: Bool = false, activity: Int = 1000,
                       extra: [String: String] = [:], mtime: Double? = nil) throws -> URL {
        var fields = extra
        if let title { fields["title"] = title }
        let file = try makeFolder(key).appendingPathComponent("\(id).json")
        try json(id, fields, archived: archived, activity: activity).write(to: file)
        if let mtime { try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: mtime / 1000)], ofItemAtPath: file.path) }
        return file
    }

    private func file(_ key: String, _ id: String) -> URL { dir(key).appendingPathComponent("\(id).json") }
    private func has(_ key: String, _ id: String) -> Bool { fm.fileExists(atPath: file(key, id).path) }
    private func object(_ key: String, _ id: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file(key, id))) as? [String: Any])
    }
    private func title(_ key: String, _ id: String) throws -> String? { try object(key, id)["title"] as? String }
    private func isArchived(_ key: String, _ id: String) throws -> Bool? { try object(key, id)["isArchived"] as? Bool }

    private func writeLog(_ account: String, _ org: String) throws {
        let line = "2026-09-30 02:35:34 [info] [LocalSessionManager] Initialization succeeded — accountId=\(account), orgId=\(org), existingSessions=0\n"
        try Data(line.utf8).write(to: paths.mainLog)
    }

    /// Relative paths of every file under `root`, sorted.
    private func listAll(_ root: URL) -> [String] {
        guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        let prefix = root.resolvingSymlinksInPath().path + "/"
        return walker.compactMap { ($0 as? URL)?.resolvingSymlinksInPath() }
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .map { String($0.path.dropFirst(prefix.count)) }.sorted()
    }

    private func engine(running: Bool = false, startMs: Double = 1_800_000_000_000) -> SessionSyncEngine {
        // Each pass gets its own instant, so stamps never collide.
        let clock = Clock(startMs)
        return SessionSyncEngine(paths: paths, isClaudeRunning: { running }, now: { clock.next() })
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func next() -> Int { lock.withLock { count += 1; return count } }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var ms: Double
        init(_ start: Double) { ms = start }
        func next() -> Date { lock.lock(); defer { lock.unlock() }; ms += 1000; return Date(timeIntervalSince1970: ms / 1000) }
    }

    func test_aDeletedLogStillLetsOtherAccountsCatchUp() async throws {
        let config = base.appendingPathComponent("config.json")
        try Data("{\"lastKnownAccountUuid\":\"\(acctA)\"}".utf8).write(to: config)
        paths.appConfig = config
        try write(keyA, sid(1), title: "new", activity: 2000)
        try write(keyB, sid(1), title: "old", activity: 1000)
        try write(keyB, sid(2), title: "new", activity: 2000)
        try write(keyA, sid(2), title: "old", activity: 1000)

        let summary = await engine(running: true).runPass()

        XCTAssertEqual(try title(keyB, sid(1)), "new")
        XCTAssertEqual(try title(keyA, sid(2)), "old", "the signed-in account's folder waits")
        XCTAssertEqual(summary.deferred, 1)
    }

    private func backups() -> [String] {
        ((try? fm.contentsOfDirectory(atPath: paths.backupsDir.path)) ?? []).sorted()
    }

    // MARK: ported tests

    func test_copiesRecordIntoEveryOtherFolderByteForByte() async throws {
        let source = try write(keyA, sid(1), title: "hello", mtime: 1_700_000_000_000)
        try makeFolder(keyB); try makeFolder(keyC)
        let summary = await engine().runPass()
        XCTAssertEqual(summary.changed, 2)
        for key in [keyB, keyC] {
            let copy = file(key, sid(1))
            XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: source))
            let attrs = try fm.attributesOfItem(atPath: copy.path)
            XCTAssertEqual((attrs[.posixPermissions] as? Int ?? 0) & 0o777, 0o600)
            XCTAssertEqual(attrs[.referenceCount] as? Int, 1)
            XCTAssertEqual((attrs[.modificationDate] as? Date)?.timeIntervalSince1970, 1_700_000_000)
        }
    }

    func test_secondPassFindsNothingToDo() async throws {
        try write(keyA, sid(1)); try write(keyB, sid(2))
        let e = engine()
        _ = await e.runPass()
        let again = await e.runPass()
        XCTAssertEqual(again.changed, 0)
        XCTAssertEqual(again.deferred, 0)
        XCTAssertEqual(again.errors, [])
    }

    func test_firstChangingPassTakesOneBackup() async throws {
        try write(keyA, sid(1)); try makeFolder(keyB)
        let e = engine()
        let first = await e.runPass()
        let name = try XCTUnwrap(first.backup)
        XCTAssertEqual(listAll(paths.backupsDir.appendingPathComponent(name)), ["\(keyA)/\(sid(1)).json"])
        try write(keyA, sid(2))
        let second = await e.runPass()
        XCTAssertNil(second.backup)
        XCTAssertEqual(backups().count, 1)
    }

    func test_noBackupWhenNothingChanges() async throws {
        try write(keyA, sid(1))
        let summary = await engine().runPass()
        XCTAssertNil(summary.backup)
        XCTAssertEqual(backups(), [])
    }

    func test_overwriteWaitsWhileFolderIsActive() async throws {
        try write(keyA, sid(1), title: "stale", activity: 100)
        try write(keyB, sid(1), title: "fresh", activity: 200)
        try writeLog(acctA, orgA)
        let during = await engine(running: true).runPass()
        XCTAssertEqual(during.deferred, 1)
        XCTAssertTrue(during.running)
        XCTAssertEqual(try title(keyA, sid(1)), "stale")
        _ = await engine(running: false).runPass()
        XCTAssertEqual(try title(keyA, sid(1)), "fresh")
    }

    func test_everyFolderUntouchedWhenRunningAndActiveUnknown() async throws {
        try write(keyA, sid(1), activity: 100)
        try write(keyB, sid(1), activity: 200)
        let summary = await engine(running: true).runPass()
        XCTAssertEqual(summary.changed, 0)
        XCTAssertEqual(summary.deferred, 1)
    }

    func test_planReportsWhatEachFolderIsAboutToTake() async throws {
        try write(keyA, sid(1)); try write(keyA, sid(2)); try makeFolder(keyB)
        let heard = PlanBox()
        let summary = await engine().runPass { heard.set($0) }
        XCTAssertEqual(heard.value, [keyB: FolderSyncProgress(pending: 2)])
        XCTAssertEqual(summary.folderProgress, [:], "every copy landed, so no folder is behind")
    }

    func test_folderProgressKeepsDeferredRecords() async throws {
        try write(keyA, sid(1), title: "stale", activity: 100)
        try write(keyB, sid(1), title: "fresh", activity: 200)
        try writeLog(acctA, orgA)
        let summary = await engine(running: true).runPass()
        XCTAssertEqual(summary.folderProgress, [keyA: FolderSyncProgress(deferred: 1)])
    }

    private final class PlanBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String: FolderSyncProgress]?
        var value: [String: FolderSyncProgress]? { lock.lock(); defer { lock.unlock() }; return stored }
        func set(_ v: [String: FolderSyncProgress]) { lock.lock(); stored = v; lock.unlock() }
    }

    func test_deletionMovesOtherCopiesToTrashAndStaysDeleted() async throws {
        try write(keyA, sid(1)); try makeFolder(keyB)
        let e = engine()
        _ = await e.runPass()
        try fm.removeItem(at: file(keyA, sid(1)))
        _ = await e.runPass()
        XCTAssertFalse(has(keyB, sid(1)))
        XCTAssertFalse(has(keyA, sid(1)))
        XCTAssertEqual(listAll(paths.trashDir).filter { $0.hasSuffix("\(keyB)/\(sid(1)).json") }.count, 1)
        let third = await e.runPass()
        XCTAssertEqual(third.changed, 0)
        XCTAssertFalse(has(keyA, sid(1)))
    }

    func test_bulkDisappearanceIsHeldAndBothResolutionsWork() async throws {
        let ids = (1...6).map(sid)
        for id in ids { try write(keyA, id) }
        try makeFolder(keyB)
        let e = engine()
        _ = await e.runPass()
        for id in ids { try fm.removeItem(at: file(keyA, id)) }
        let held = await e.runPass()
        XCTAssertEqual(held.held, [keyA: ids])
        XCTAssertTrue(ids.allSatisfy { has(keyB, $0) })
        XCTAssertFalse(ids.contains { has(keyA, $0) })
        _ = await e.runPass(heldResolution: .restore(held.held))
        XCTAssertTrue(ids.allSatisfy { has(keyA, $0) })
        XCTAssertEqual(try SyncState.load(paths).held, [:])

        // Same disappearance again, resolved the other way.
        for id in ids { try fm.removeItem(at: file(keyA, id)) }
        let again = await e.runPass()
        _ = await e.runPass(heldResolution: .delete(again.held, askedAt: Date().timeIntervalSince1970 * 1000))
        XCTAssertFalse(ids.contains { has(keyB, $0) })
        XCTAssertEqual(listAll(paths.trashDir).count, 6)
    }

    func test_sessionFoldersContainOnlyWhatTheAppExpects() async throws {
        try write(keyA, sid(1)); try write(keyB, sid(1), activity: 9999); try makeFolder(keyC)
        _ = await engine().runPass()
        XCTAssertEqual(listAll(paths.sessionsRoot), [keyA, keyB, keyC].map { "\($0)/\(sid(1)).json" })
        XCTAssertEqual(listAll(paths.stagingDir), [])
    }

    func test_existingHintIsRewrittenOnDisk() async throws {
        try write(keyA, sid(1), archived: true)
        try makeFolder(keyB)
        let hint = dir(keyB).appendingPathComponent(SessionScanner.hintFile)
        try Data(#"{"v":1,"archived":[]}"#.utf8).write(to: hint)
        _ = await engine().runPass()
        let written = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: hint)) as? [String: Any])
        XCTAssertEqual(written["v"] as? Int, 1)
        XCTAssertEqual(written["archived"] as? [String], [sid(1)])
        XCTAssertFalse(fm.fileExists(atPath: dir(keyA).appendingPathComponent(SessionScanner.hintFile).path))
    }

    func test_unfamiliarLayoutStopsBeforeAnyWrite() async throws {
        try write(keyA, sid(1))
        for n in 2...4 { try Data("garbage".utf8).write(to: file(keyA, sid(n))) }
        try makeFolder(keyB)
        let summary = await engine().runPass()
        XCTAssertEqual(summary.abort, "only 1 of 4 record files are readable")
        XCTAssertFalse(has(keyB, sid(1)))
        XCTAssertEqual(backups(), [])
        XCTAssertFalse(fm.fileExists(atPath: paths.stateFile.path))
    }

    func test_failureOnOneFolderDoesNotStopOthers() async throws {
        try write(keyA, sid(1))
        let locked = try makeFolder(keyB); try makeFolder(keyC)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)
        let summary = await engine().runPass()
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
        XCTAssertEqual(summary.errors, ["create \(keyB)/\(sid(1)): EACCES"])
        XCTAssertTrue(has(keyC, sid(1)))
        _ = await engine().runPass()
        XCTAssertTrue(has(keyB, sid(1)))
    }

    func test_overwriteSkippedWhenTargetChangedDuringStaging() throws {
        try write(keyA, sid(1), title: "winner", activity: 200)
        try write(keyB, sid(1), title: "old", activity: 100, mtime: 1_000_000)
        let scan = try SessionScanner.scan(root: paths.sessionsRoot)
        let folders = Dictionary(uniqueKeysWithValues: scan.folders.map { ($0.key, $0) })
        let action = SyncAction.overwrite(folder: keyB, id: sid(1), from: keyA, patch: RecordPatch())
        let reason = try SyncApplier.applyOne(action, byKey: folders, paths: paths, stamp: "test") {
            XCTAssertEqual(listAll(paths.stagingDir).count, 1)
            try write(keyB, sid(1), title: "app", activity: 300, mtime: 2_000_000)
        }
        XCTAssertEqual(reason, "changed-since-scan")
        XCTAssertEqual(try title(keyB, sid(1)), "app")
        XCTAssertEqual(listAll(paths.stagingDir), [])
    }

    func test_overwriteSkippedWhenTargetChangedAfterScan() throws {
        try write(keyA, sid(1), title: "winner", activity: 200)
        try write(keyB, sid(1), title: "old", activity: 100, mtime: 1_000_000)
        let scan = try SessionScanner.scan(root: paths.sessionsRoot)
        try write(keyB, sid(1), title: "app wrote this meanwhile", activity: 300, mtime: 2_000_000)
        let action = SyncAction.overwrite(folder: keyB, id: sid(1), from: keyA, patch: RecordPatch())
        let results = SyncApplier.apply([action], scan: scan, paths: paths, stamp: "test")
        XCTAssertTrue(results.done.isEmpty)
        XCTAssertEqual(results.skipped.map(\.reason), ["changed-since-scan"])
        XCTAssertEqual(try title(keyB, sid(1)), "app wrote this meanwhile")
    }

    func test_createSkippedWhenTargetAppearedAfterScan() throws {
        try write(keyA, sid(1), title: "winner")
        try makeFolder(keyB)
        let scan = try SessionScanner.scan(root: paths.sessionsRoot)
        try write(keyB, sid(1), title: "app created this meanwhile")
        let action = SyncAction.create(folder: keyB, id: sid(1), from: keyA, patch: RecordPatch())
        let results = SyncApplier.apply([action], scan: scan, paths: paths, stamp: "test")
        XCTAssertEqual(results.skipped.map(\.reason), ["appeared-since-scan"])
        XCTAssertEqual(try title(keyB, sid(1)), "app created this meanwhile")
    }

    func test_corruptStateIsSetAsideAndPassActsFirst() async throws {
        try write(keyA, sid(1)); try makeFolder(keyB)
        try fm.createDirectory(at: paths.stateDir, withIntermediateDirectories: true)
        try Data("{broken".utf8).write(to: paths.stateFile)
        _ = await engine().runPass()
        XCTAssertTrue(has(keyB, sid(1)))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: paths.stateDir.path).contains { $0.hasPrefix("state.json.corrupt-") })
        XCTAssertEqual(try SyncState.load(paths).known[keyB], [sid(1)])
    }

    func test_afterACorruptStateTheLegacyOneIsNotReadAgain() throws {
        let api = paths.stateDir.deletingLastPathComponent().appendingPathComponent("api-sessions", isDirectory: true)
        let p = SessionSyncPaths(sessionsRoot: paths.sessionsRoot, mainLog: paths.mainLog, stateDir: paths.stateDir, apiSessionsRoot: api)
        try fm.createDirectory(at: p.stateDir, withIntermediateDirectories: true)
        var legacy = SyncState.empty
        legacy.known = [keyA: [sid(1)]]
        try JSONEncoder().encode(legacy).write(to: p.legacyStateFile)
        try Data("{broken".utf8).write(to: p.stateFile)
        XCTAssertEqual(try SyncState.load(p).known, [:])
        XCTAssertEqual(try SyncState.load(p).known, [:])
    }

    func test_restoredFileOfTheSameSizeAndDateIsNotReplaced() throws {
        try write(keyA, sid(1), title: "winner", activity: 200)
        try write(keyB, sid(1), title: "old", activity: 100, mtime: 1_000_000)
        let scan = try SessionScanner.scan(root: paths.sessionsRoot)
        let folders = Dictionary(uniqueKeysWithValues: scan.folders.map { ($0.key, $0) })
        try write(keyB, sid(1), title: "new", activity: 300, mtime: 1_000_000)
        for action in [SyncAction.overwrite(folder: keyB, id: sid(1), from: keyA, patch: RecordPatch()), .trash(folder: keyB, id: sid(1))] {
            XCTAssertEqual(
                try SyncApplier.applyOne(action, byKey: folders, paths: paths, stamp: "test"), "changed-since-scan")
        }
        XCTAssertEqual(try title(keyB, sid(1)), "new")
    }

    func test_archivedCopyThatAppearedSinceTheScanStaysInTheList() throws {
        try write(keyA, sid(1), archived: true)
        let list = try makeFolder(keyB).appendingPathComponent(SessionScanner.hintFile)
        try Data(#"{"v":1,"archived":[]}"#.utf8).write(to: list)
        let scan = try SessionScanner.scan(root: paths.sessionsRoot)
        try write(keyB, sid(1), archived: true)
        let results = SyncApplier.apply(
            [.create(folder: keyB, id: sid(1), from: keyA, patch: RecordPatch()), .hint(folder: keyB, ids: [sid(1)])],
            scan: scan, paths: paths, stamp: "test")
        XCTAssertEqual(results.skipped.map(\.reason), ["appeared-since-scan"])
        let written = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: list)) as? [String: Any])
        XCTAssertEqual(written["archived"] as? [String], [sid(1)])
    }

    func test_archiveReachesOtherAccountsAfterRewrite() async throws {
        try write(keyA, sid(1), mtime: 1_700_000_000_000)
        try makeFolder(keyB); try makeFolder(keyC)
        _ = await engine().runPass()
        // Archived under A; then Claude, open on B, writes B's copy from memory with a newer file time.
        try write(keyA, sid(1), archived: true, mtime: 1_700_000_100_000)
        try write(keyB, sid(1), mtime: 1_700_000_200_000)
        try writeLog(acctB, orgB)
        let during = await engine(running: true).runPass()
        XCTAssertEqual(try isArchived(keyA, sid(1)), true, "the archive is not undone where it happened")
        XCTAssertEqual(try isArchived(keyC, sid(1)), true)
        XCTAssertEqual(try isArchived(keyB, sid(1)), false, "the open account is left to Claude")
        XCTAssertEqual(during.deferred, 1)
        // Claude touches B again while it stays open: still not mistaken for an unarchive.
        try write(keyB, sid(1), mtime: 1_700_000_300_000)
        _ = await engine(running: true).runPass()
        XCTAssertEqual(try isArchived(keyA, sid(1)), true)
        XCTAssertEqual(try isArchived(keyC, sid(1)), true)
        _ = await engine().runPass()
        for key in [keyA, keyB, keyC] { XCTAssertEqual(try isArchived(key, sid(1)), true, key) }
        let settled = await engine().runPass()
        XCTAssertEqual(settled.changed, 0)
    }

    func test_unarchiveReachesOtherAccounts() async throws {
        try write(keyA, sid(1), archived: true, mtime: 1_700_000_000_000)
        try makeFolder(keyB)
        _ = await engine().runPass()
        XCTAssertEqual(try isArchived(keyB, sid(1)), true)
        try write(keyB, sid(1), archived: false, mtime: 1_699_000_000_000)
        _ = await engine().runPass()
        XCTAssertEqual(try isArchived(keyA, sid(1)), false)
        XCTAssertEqual(try isArchived(keyB, sid(1)), false)
    }

    func test_changedArchiveFlagKeepsRestOfRecordByteForByte() async throws {
        let extra = ["nested": #"{"isArchived":"not this one"}"#]
        try write(keyA, sid(1), title: "Ünïcode — title", extra: extra, mtime: 1_700_000_000_000)
        try makeFolder(keyB)
        _ = await engine().runPass()
        try write(keyA, sid(1), title: "Ünïcode — title", archived: true, extra: extra, mtime: 1_699_000_000_000)
        try write(keyB, sid(1), title: "Ünïcode — title", extra: extra, mtime: 1_700_000_500_000)
        _ = await engine().runPass()
        let a = try Data(contentsOf: file(keyA, sid(1)))
        let b = try Data(contentsOf: file(keyB, sid(1)))
        XCTAssertEqual(b, a)
        XCTAssertEqual((try object(keyB, sid(1))["nested"] as? [String: Any])?["isArchived"] as? String, "not this one")
    }

    // MARK: Swift-only

    func test_summaryReportsSkipsStateAndLastChange() async throws {
        try write(keyA, sid(1)); try makeFolder(keyB)
        let summary = await engine().runPass()
        XCTAssertEqual(summary.folders, 2)
        XCTAssertEqual(summary.sessions, 1)
        XCTAssertEqual(summary.lastChange, Date(timeIntervalSince1970: 1_800_000_001))
        XCTAssertEqual(try SyncState.load(paths).lastChange, 1_800_000_001_000)
        // A pass that changes nothing leaves the state file alone.
        let before = try Data(contentsOf: paths.stateFile)
        let again = await engine().runPass()
        XCTAssertEqual(again.lastChange, summary.lastChange)
        XCTAssertEqual(try Data(contentsOf: paths.stateFile), before)
    }

    func test_createKeepsARecordThatAppearedAndLeavesNoStagedFile() throws {
        try write(keyA, sid(1), title: "winner")
        try makeFolder(keyB)
        let scan = try SessionScanner.scan(root: paths.sessionsRoot)
        try write(keyB, sid(1), title: "app created this meanwhile")
        let action = SyncAction.create(folder: keyB, id: sid(1), from: keyA, patch: RecordPatch())
        let results = SyncApplier.apply([action], scan: scan, paths: paths, stamp: "test")
        XCTAssertEqual(results.skipped.map(\.reason), ["appeared-since-scan"])
        XCTAssertTrue(results.errors.isEmpty)
        XCTAssertEqual(try title(keyB, sid(1)), "app created this meanwhile")
        XCTAssertEqual(listAll(paths.stagingDir), [])
    }

    func test_stagingFolderIsPrivate() throws {
        try write(keyA, sid(1)); try makeFolder(keyB)
        try fm.createDirectory(at: paths.stagingDir, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o755])
        let scan = try SessionScanner.scan(root: paths.sessionsRoot)
        let action = SyncAction.create(folder: keyB, id: sid(1), from: keyA, patch: RecordPatch())
        XCTAssertEqual(SyncApplier.apply([action], scan: scan, paths: paths, stamp: "t").done.count, 1)
        let mode = try fm.attributesOfItem(atPath: paths.stagingDir.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o700)
    }

    func test_backupKeepsEachRecordsModificationTime() throws {
        let t1 = 1_700_000_000_000.0, t2 = 1_650_000_000_000.0
        try write(keyA, sid(1), mtime: t1); try write(keyB, sid(2), mtime: t2)
        try SyncApplier.takeBackup(paths, name: "B")
        let copy = paths.backupsDir.appendingPathComponent("B", isDirectory: true)
        let m1 = try fm.attributesOfItem(atPath: copy.appendingPathComponent("\(keyA)/\(sid(1)).json").path)[.modificationDate] as? Date
        let m2 = try fm.attributesOfItem(atPath: copy.appendingPathComponent("\(keyB)/\(sid(2)).json").path)[.modificationDate] as? Date
        XCTAssertEqual(m1, Date(timeIntervalSince1970: t1 / 1000))
        XCTAssertEqual(m2, Date(timeIntervalSince1970: t2 / 1000))
    }

    func test_lastChangeKeepsStoredValueWhenStateCannotBeSaved() async throws {
        try write(keyA, sid(1)); try makeFolder(keyB)
        let first = await engine().runPass()
        XCTAssertNotNil(first.lastChange)
        // A new record needs copying, but the state folder can no longer be modified.
        try write(keyA, sid(2))
        XCTAssertEqual(chflags(paths.stateDir.path, UInt32(UF_IMMUTABLE)), 0)
        let second = await engine(startMs: 1_900_000_000_000).runPass()
        XCTAssertEqual(second.changed, 1)
        XCTAssertTrue(second.errors.contains { $0.hasPrefix("state:") }, "\(second.errors)")
        XCTAssertEqual(second.lastChange, first.lastChange)
    }

    func test_trashAndBackupPathsAndRefusalToOverwriteBackup() throws {
        try write(keyA, sid(1)); try write(keyB, sid(1))
        let scan = try SessionScanner.scan(root: paths.sessionsRoot)
        let results = SyncApplier.apply([.trash(folder: keyB, id: sid(1))], scan: scan, paths: paths, stamp: "S")
        XCTAssertEqual(results.done.count, 1)
        XCTAssertTrue(fm.fileExists(atPath: paths.trashDir.appendingPathComponent("S/\(keyB)/\(sid(1)).json").path))
        try SyncApplier.takeBackup(paths, name: "B")
        XCTAssertEqual(listAll(paths.backupsDir.appendingPathComponent("B")), ["\(keyA)/\(sid(1)).json"])
        XCTAssertThrowsError(try SyncApplier.takeBackup(paths, name: "B"))
    }

    func test_standardPaths() {
        let p = SessionSyncPaths.standard(home: URL(fileURLWithPath: "/h"))
        XCTAssertEqual(p.sessionsRoot.path, "/h/Library/Application Support/Claude/claude-code-sessions")
        XCTAssertEqual(p.mainLog.path, "/h/Library/Logs/Claude/main.log")
        XCTAssertEqual(p.stateFile.path, "/h/Library/Application Support/CrossBar/session-sync/state-with-api.json")
        XCTAssertEqual(p.apiSessionsRoot?.path, "/h/Library/Application Support/Claude-3p/claude-code-sessions")
        XCTAssertEqual(p.trashDir.lastPathComponent, "trash")
    }

    // MARK: the API sign-in's own data folder

    private func logOpenAccount() throws {
        try Data("[LocalSessionManager] Initialization succeeded — accountId=\(acctA), orgId=\(orgA), existingSessions=0\n".utf8)
            .write(to: paths.mainLog)
    }

    func test_apiFolderSyncsBothWaysAndIsBackedUp() async throws {
        let p = try apiPaths()
        try write(keyA, sid(1))
        try json(sid(2)).write(to: apiFile(p, 2))
        let summary = await SessionSyncEngine(paths: p, isClaudeRunning: { false }).runPass()
        XCTAssertNil(summary.abort)
        XCTAssertEqual(summary.changed, 2)
        XCTAssertTrue(fm.fileExists(atPath: apiFile(p, 1).path))
        XCTAssertTrue(fm.fileExists(atPath: dir(keyA).appendingPathComponent("\(sid(2)).json").path))
        let backup = try XCTUnwrap(summary.backup)
        XCTAssertEqual(listAll(p.backupsDir.appendingPathComponent(backup)), ["\(keyA)/\(sid(1)).json"])
        XCTAssertEqual(listAll(p.backupsDir.appendingPathComponent("\(backup)-Claude-3p")), ["\(keyB)/\(sid(2)).json"])
        XCTAssertFalse(fm.fileExists(atPath: p.legacyStateFile.path))
    }

    func test_theDataFoldersClaudeHasLockedAreProtected() throws {
        let p = try apiPaths()
        let apiKey = SessionSyncPaths.apiKeyPrefix + keyB
        // The log goes on naming the subscription account while Claude is on the API folder.
        try logOpenAccount()
        let folders = try scannedFolders(p)
        func guarded(running: Bool = true) -> Set<String> {
            ActiveFolder.protectedKeys(running: running, paths: p, folders: folders)
        }
        XCTAssertEqual(guarded(), [keyA, apiKey], "it is starting, and has locked neither yet")
        let quitSubscription = try lock(p.sessionsRoot)
        XCTAssertEqual(guarded(), [keyA])
        let quitAPI = try lock(p.apiSessionsRoot!)
        XCTAssertEqual(guarded(), [keyA, apiKey], "two copies, however long either has been idle")
        quitSubscription()
        XCTAssertEqual(guarded(), [apiKey])
        quitAPI()
        XCTAssertEqual(guarded(running: false), [])
        let quitWebView = try lock(p.apiSessionsRoot!, "Local Storage/leveldb/LOCK")
        XCTAssertEqual(guarded(), [apiKey])
        quitWebView()
    }

    func test_theOpenAccountIsStillFoundWithoutALogWhenThereIsAnApiFolder() throws {
        var p = try apiPaths()
        p.appConfig = base.appendingPathComponent("config.json")
        try Data(#"{"lastKnownAccountUuid":"\#(acctA)"}"#.utf8).write(to: p.appConfig!)
        let quit = try lock(p.sessionsRoot)
        defer { quit() }
        XCTAssertEqual(ActiveFolder.protectedKeys(running: true, paths: p, folders: try scannedFolders(p)), [keyA])
    }

    func test_openApiAccountIsNotOverwrittenWhileItIsInUse() async throws {
        let p = try apiPaths()
        try write(keyA, sid(1), title: "new", activity: 2000)
        try json(sid(1), ["title": "old"], activity: 1000).write(to: apiFile(p, 1))
        try logOpenAccount()
        let quit = try lock(p.apiSessionsRoot!)
        let open = await SessionSyncEngine(paths: p, isClaudeRunning: { true }).runPass()
        XCTAssertEqual(open.deferred, 1)
        XCTAssertEqual(open.changed, 0)
        quit()
        let closed = await SessionSyncEngine(paths: p, isClaudeRunning: { false }).runPass()
        XCTAssertEqual(closed.changed, 1)
        XCTAssertEqual(try Data(contentsOf: dir(keyA).appendingPathComponent("\(sid(1)).json")), try Data(contentsOf: apiFile(p, 1)))
    }

    func test_scheduledTasksStayOutOfTheApiFolder() async throws {
        let p = try apiPaths()
        try write(keyA, sid(1))
        try write(keyB, sid(1))
        let tasks = Data(#"{"scheduledTasks":[{"id":"daily","cron":"0 9 * * *"}]}"#.utf8)
        try tasks.write(to: dir(keyA).appendingPathComponent("scheduled-tasks.json"))
        let summary = await SessionSyncEngine(paths: p, isClaudeRunning: { false }).runPass()
        XCTAssertEqual(summary.errors, [])
        XCTAssertTrue(fm.fileExists(atPath: dir(keyB).appendingPathComponent("scheduled-tasks.json").path))
        XCTAssertTrue(fm.fileExists(atPath: apiFile(p, 1).path))
        XCTAssertFalse(fm.fileExists(atPath: p.apiSessionsRoot!.appendingPathComponent("\(keyB)/scheduled-tasks.json").path))
    }

    func test_withoutAnApiFolderTheAccountsAreSyncedAsBefore() async throws {
        var p = paths!
        p.apiSessionsRoot = base.appendingPathComponent("none/claude-code-sessions")
        try write(keyA, sid(1))
        try fm.createDirectory(at: dir(keyB), withIntermediateDirectories: true)
        let summary = await SessionSyncEngine(paths: p, isClaudeRunning: { false }).runPass()
        XCTAssertNil(summary.abort)
        XCTAssertEqual(summary.changed, 1)
        XCTAssertFalse(fm.fileExists(atPath: p.apiSessionsRoot!.path))
    }

    func test_openSubscriptionAccountIsNotOverwrittenByNewerApiCopy() async throws {
        let p = try apiPaths()
        try write(keyA, sid(1), title: "old", activity: 1000)
        try json(sid(1), ["title": "new"], activity: 2000).write(to: apiFile(p, 1))
        try logOpenAccount()
        let quitClaude = try lock(p.sessionsRoot)
        let open = await SessionSyncEngine(paths: p, isClaudeRunning: { true }).runPass()
        XCTAssertEqual(open.deferred, 1)
        XCTAssertEqual(open.changed, 0)
        quitClaude()
        let quit = await SessionSyncEngine(paths: p, isClaudeRunning: { false }).runPass()
        XCTAssertEqual(quit.changed, 1)
        XCTAssertEqual(try Data(contentsOf: dir(keyA).appendingPathComponent("\(sid(1)).json")), try Data(contentsOf: apiFile(p, 1)))
    }

    func test_stateFromBeforeTheApiFolderIsKeptWithoutItsBackup() throws {
        let p = try apiPaths()
        try SyncState(known: [keyA: [sid(1)]], firstBackup: "old").save(paths)
        let state = try SyncState.load(p)
        XCTAssertEqual(state.known, [keyA: [sid(1)]])
        XCTAssertNil(state.firstBackup)
    }

    // MARK: cross-process lock

    private actor Gate {
        private var entered = false
        private var open = false
        func enter() async {
            entered = true
            while !open { try? await Task.sleep(for: .milliseconds(5)) }
        }
        func waitEntered() async { while !entered { try? await Task.sleep(for: .milliseconds(5)) } }
        func release() { open = true }
    }

    func test_secondEngineSkipsWhileTheFirstHoldsTheLockAndRunsAfter() async throws {
        try write(keyA, sid(1))
        try makeFolder(keyB)
        let gate = Gate()
        let first = SessionSyncEngine(paths: paths, isClaudeRunning: { await gate.enter(); return false })
        let second = SessionSyncEngine(paths: paths, isClaudeRunning: { false })
        let running = Task { await first.runPass() }
        await gate.waitEntered()

        let skipped = await second.runPass()
        XCTAssertNil(skipped.abort)
        XCTAssertEqual(skipped.changed, 0)
        XCTAssertEqual(skipped.notes, ["another CrossBar is syncing"])
        XCTAssertFalse(has(keyB, sid(1)))
        XCTAssertFalse(fm.fileExists(atPath: paths.stateFile.path))

        await gate.release()
        _ = await running.value
        XCTAssertTrue(has(keyB, sid(1)))

        let after = await second.runPass()
        XCTAssertEqual(after.notes, [])
        XCTAssertNil(after.abort)
    }

    func test_lockIsReleasedAfterAPassThatAborts() async throws {
        try write(keyA, sid(1))
        for n in 2...4 { try Data("garbage".utf8).write(to: file(keyA, sid(n))) }
        try makeFolder(keyB)
        let engine = SessionSyncEngine(paths: paths, isClaudeRunning: { false })
        let aborted = await engine.runPass()
        XCTAssertEqual(aborted.abort, "only 1 of 4 record files are readable")
        let other = SessionSyncEngine(paths: paths, isClaudeRunning: { false })
        let summary = await other.runPass()
        XCTAssertFalse(summary.skipped)
        XCTAssertEqual(summary.abort, "only 1 of 4 record files are readable", "the second engine ran its own pass")
    }

    func test_skippedPassIsMarkedSkipped() async throws {
        let gate = Gate()
        let first = SessionSyncEngine(paths: paths, isClaudeRunning: { await gate.enter(); return false })
        let running = Task { await first.runPass() }
        await gate.waitEntered()
        let skipped = await SessionSyncEngine(paths: paths, isClaudeRunning: { false }).runPass()
        XCTAssertTrue(skipped.skipped)
        await gate.release()
        let ran = await running.value
        XCTAssertFalse(ran.skipped)
    }

    func test_unopenableLockFileIsSkippedWithItsOwnReason() async throws {
        // A folder where the lock file should be cannot be opened for writing.
        try fm.createDirectory(at: paths.lockFile, withIntermediateDirectories: true)
        let summary = await SessionSyncEngine(paths: paths, isClaudeRunning: { false }).runPass()
        XCTAssertTrue(summary.skipped)
        XCTAssertNil(summary.abort)
        XCTAssertTrue(summary.notes.first?.hasPrefix("could not open the session sync lock: ") ?? false, "\(summary.notes)")
    }
}

extension SessionSyncEngineTests {
    /// Subscription account A in `Claude`, API account B in `Claude-3p`.
    private func apiPaths() throws -> SessionSyncPaths {
        var p = paths!
        p.apiSessionsRoot = base.appendingPathComponent("3p/claude-code-sessions")
        try fm.createDirectory(at: p.apiSessionsRoot!.appendingPathComponent(keyB), withIntermediateDirectories: true)
        return p
    }

    /// Locks a file of the data folder that holds `sessionsRoot`, as a running Claude does.
    private func lock(_ sessionsRoot: URL, _ name: String = "running-app.lock") throws -> () -> Void {
        let file = sessionsRoot.deletingLastPathComponent().appendingPathComponent(name)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let descriptor = open(file.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        return { close(descriptor) }
    }

    private func apiFile(_ p: SessionSyncPaths, _ n: Int) -> URL {
        p.apiSessionsRoot!.appendingPathComponent("\(keyB)/\(sid(n)).json")
    }

    private func scannedFolders(_ p: SessionSyncPaths) throws -> [SessionFolder] {
        for key in [keyA, keyB] { try fm.createDirectory(at: dir(key), withIntermediateDirectories: true) }
        var cache = SessionScanCache()
        let folders = try SessionScanner.scan(root: p.sessionsRoot, cache: &cache).folders
            + SessionScanner.scan(root: p.apiSessionsRoot!, usesAPIKey: true, cache: &cache).folders
        XCTAssertEqual(folders.map(\.key), [keyA, keyB, SessionSyncPaths.apiKeyPrefix + keyB])
        return folders
    }
}

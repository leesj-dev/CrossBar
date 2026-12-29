import XCTest
@testable import CrossBarSessions

final class ListSyncTests: XCTestCase {
    private let keyA = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa/a0a0a0a0-a0a0-4a0a-8a0a-a0a0a0a0a0a0"
    private let keyB = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb/b0b0b0b0-b0b0-4b0b-8b0b-b0b0b0b0b0b0"
    private var base: URL!
    private var paths: SessionSyncPaths!
    private var memory: [String: ListMemory] = [:]
    private let fm = FileManager.default

    override func setUpWithError() throws {
        base = fm.temporaryDirectory.appendingPathComponent("crossbar-lists-\(UUID().uuidString)", isDirectory: true)
        paths = SessionSyncPaths(sessionsRoot: base.appendingPathComponent("claude-code-sessions"),
                                 mainLog: base.appendingPathComponent("main.log"),
                                 stateDir: base.appendingPathComponent("state"))
        for key in [keyA, keyB] { try fm.createDirectory(at: dir(key), withIntermediateDirectories: true) }
    }

    override func tearDown() { try? fm.removeItem(at: base) }

    private func dir(_ key: String) -> URL { paths.sessionsRoot.appendingPathComponent(key, isDirectory: true) }

    private func write(_ key: String, _ tasks: [[String: Any]]) throws {
        try JSONSerialization.data(withJSONObject: ["scheduledTasks": tasks, "runsHereSince": 1])
            .write(to: dir(key).appendingPathComponent("scheduled-tasks.json"))
    }

    private func tasks(_ key: String) throws -> [String: [String: Any]] {
        let data = try Data(contentsOf: dir(key).appendingPathComponent("scheduled-tasks.json"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let list = try XCTUnwrap(root["scheduledTasks"] as? [[String: Any]])
        return Dictionary(uniqueKeysWithValues: list.map { ($0["id"] as! String, $0) })
    }

    private func pass(protected: Set<String> = []) throws {
        let folders = try SessionScanner.scan(root: paths.sessionsRoot).folders
        for list in SyncedList.all {
            let outcome = ListSync.run(list, folders: folders, memory: memory[list.path] ?? ListMemory(),
                                       protectedKeys: protected, paths: paths, stamp: UUID().uuidString)
            XCTAssertEqual(outcome.errors, [])
            memory[list.path] = outcome.memory
        }
    }

    func test_listChangedAfterTrashCopySurvivesReplacement() throws {
        let target = dir(keyB).appendingPathComponent("scheduled-tasks.json")
        let original = Data(#"{"scheduledTasks":[]}"#.utf8)
        let changed = Data(#"{"scheduledTasks":[{"id":"new"}]}"#.utf8)
        try original.write(to: target)
        var read = stat()
        XCTAssertEqual(lstat(target.path, &read), 0)
        try changed.write(to: target)
        let written = try ListSync.writePrivateFile(original, to: target, staging: paths.stagingDir,
                                                    replacing: SessionScanCache.Signature(read))
        XCTAssertFalse(written)
        XCTAssertFalse(try ListSync.writePrivateFile(original, to: target, staging: paths.stagingDir, replacing: nil))
        XCTAssertEqual(try Data(contentsOf: target), changed)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: paths.stagingDir.path), [])
    }

    func test_unknownArraysAreLeftAloneOnFirstAndLaterPasses() throws {
        let file = dir(keyB).appendingPathComponent("scheduled-tasks.json")
        try write(keyA, [["id": "t"]])
        let unknown = Data(#"{"renamed":[]}"#.utf8)
        try unknown.write(to: file)
        try pass()
        XCTAssertEqual(try Data(contentsOf: file), unknown)
        try write(keyB, [["id": "t"]])
        try pass()
        try Data("{}".utf8).write(to: file)
        try pass()
        XCTAssertNotNil(try tasks(keyA)["t"])
        XCTAssertEqual(try Data(contentsOf: file), Data("{}".utf8))
    }

    func test_aFileWithAnItemInAnotherArrayIsLeftAlone() throws {
        func file(_ key: String) -> URL { dir(key).appendingPathComponent("backlog/tasks.json") }
        for key in [keyA, keyB] {
            try fm.createDirectory(at: file(key).deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        // Written by the rule known here, the item would move to the other array.
        let moved = Data(#"{"version":1,"items":[{"id":"x","host":"h"}],"hostItems":[]}"#.utf8)
        try moved.write(to: file(keyA))
        try Data(#"{"version":1,"items":[{"id":"a"}],"hostItems":[]}"#.utf8).write(to: file(keyB))
        try pass()
        XCTAssertEqual(try Data(contentsOf: file(keyA)), moved)
    }

    func test_missingArrayDeletesNothingElsewhere() throws {
        func file(_ key: String) -> URL { dir(key).appendingPathComponent("backlog/tasks.json") }
        let full = Data(#"{"version":1,"items":[{"id":"a"}],"hostItems":[{"id":"x","host":"h"}]}"#.utf8)
        for key in [keyA, keyB] {
            try fm.createDirectory(at: file(key).deletingLastPathComponent(), withIntermediateDirectories: true)
            try full.write(to: file(key))
        }
        try pass()
        try Data(#"{"version":1,"items":[]}"#.utf8).write(to: file(keyA))
        try pass()
        for key in [keyA, keyB] {
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file(key))) as? [String: Any])
            XCTAssertEqual((root["hostItems"] as? [[String: Any]])?.compactMap { $0["id"] as? String }, ["x"])
            XCTAssertEqual((root["items"] as? [Any])?.count, 0)
        }
    }

    func test_newFolderGetsTasksButNoEmptyFileIsCreated() throws {
        try fm.removeItem(at: dir(keyB))
        try pass()
        XCTAssertFalse(fm.fileExists(atPath: dir(keyA).appendingPathComponent("scheduled-tasks.json").path))
        try write(keyA, [["id": "t"]])
        try pass()
        try fm.createDirectory(at: dir(keyB), withIntermediateDirectories: true)
        try pass()
        XCTAssertNotNil(try tasks(keyB)["t"])
        XCTAssertNotNil(try tasks(keyA)["t"])
    }

    func test_missingListIsRefilledEvenWhenAllCopiesDisappear() throws {
        try write(keyA, [["id": "t"]])
        try pass()
        try fm.removeItem(at: dir(keyB).appendingPathComponent("scheduled-tasks.json"))
        try pass()
        XCTAssertNotNil(try tasks(keyA)["t"])
        XCTAssertNotNil(try tasks(keyB)["t"])
        for key in [keyA, keyB] { try fm.removeItem(at: dir(key).appendingPathComponent("scheduled-tasks.json")) }
        try pass()
        for key in [keyA, keyB] { XCTAssertNotNil(try tasks(key)["t"]) }
    }

    func test_aTaskReachesTheOtherAccountWithItsLatestRun() throws {
        try write(keyA, [["id": "t", "enabled": true, "lastScheduledFor": "2026-12-02T00:00:00.000Z"]])
        try pass()
        XCTAssertEqual(try tasks(keyB)["t"]?["lastScheduledFor"] as? String, "2026-12-02T00:00:00.000Z")

        try write(keyB, [["id": "t", "enabled": true, "lastScheduledFor": "2026-12-03T00:00:00.000Z"]])
        try pass()
        XCTAssertEqual(try tasks(keyA)["t"]?["lastScheduledFor"] as? String, "2026-12-03T00:00:00.000Z")
    }

    func test_aOneTimeTaskMovedToANewTimeIsNotTakenAsAlreadyRun() throws {
        let ran = "2026-12-02T00:00:00.000Z"
        try write(keyA, [["id": "t", "enabled": false, "fireAt": 1000, "lastRunAt": ran]])
        try pass()
        XCTAssertEqual(try tasks(keyB)["t"]?["lastRunAt"] as? String, ran)

        try write(keyB, [["id": "t", "enabled": true, "fireAt": 2000]])
        try pass(protected: [keyA]) // the old copy stays for a while
        try pass()
        for key in [keyA, keyB] {
            XCTAssertEqual(try tasks(key)["t"]?["fireAt"] as? Int, 2000)
            XCTAssertNil(try tasks(key)["t"]?["lastRunAt"])
        }
    }

    func test_anEditInOneAccountWinsOverTheStaleOpenOne() throws {
        try write(keyA, [["id": "t", "enabled": true]])
        try pass()
        try write(keyB, [["id": "t", "enabled": false]])
        try pass(protected: [keyA])
        XCTAssertEqual(try tasks(keyA)["t"]?["enabled"] as? Bool, true, "the open account is left to Claude")
        try pass()
        XCTAssertEqual(try tasks(keyA)["t"]?["enabled"] as? Bool, false)
        XCTAssertEqual(try tasks(keyB)["t"]?["enabled"] as? Bool, false)
    }

    func test_aRemovalSpreadsAndStaysEvenThroughAProtectedFolder() throws {
        try write(keyA, [["id": "t"]])
        try pass()
        try write(keyB, [])
        try pass(protected: [keyA])
        try pass(protected: [keyA])
        XCTAssertNotNil(try tasks(keyA)["t"])
        XCTAssertNil(try tasks(keyB)["t"])
        try pass()
        XCTAssertNil(try tasks(keyA)["t"])
        XCTAssertNil(try tasks(keyB)["t"])

        try write(keyA, [["id": "t", "cronExpression": "1 1 * * *"]]) // made again under the same name
        try pass()
        XCTAssertNotNil(try tasks(keyB)["t"])
    }

    func test_aFileThatLostEverythingIsRefilledAndAnUnreadableOneIsLeftAlone() throws {
        try write(keyA, (0..<6).map { ["id": "t\($0)"] })
        try pass()
        try write(keyB, [])
        try pass()
        XCTAssertEqual(try tasks(keyB).count, 6)

        let file = dir(keyB).appendingPathComponent("scheduled-tasks.json")
        try Data("{".utf8).write(to: file)
        try pass()
        XCTAssertEqual(try Data(contentsOf: file), Data("{".utf8))
        XCTAssertEqual(try tasks(keyA).count, 6)
    }

    func test_backlogItemsKeepTheirListAndANewerFormatIsUntouched() throws {
        let backlog = dir(keyA).appendingPathComponent("backlog/tasks.json")
        try fm.createDirectory(at: backlog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"version":1,"items":[{"id":"todo_1"}],"hostItems":[{"id":"todo_2","host":"h"}]}"#.utf8).write(to: backlog)
        try pass()
        let copy = dir(keyB).appendingPathComponent("backlog/tasks.json")
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: copy)) as? [String: Any])
        XCTAssertEqual((root["items"] as? [[String: Any]])?.map { $0["id"] as! String }, ["todo_1"])
        XCTAssertEqual((root["hostItems"] as? [[String: Any]])?.map { $0["id"] as! String }, ["todo_2"])

        let newer = Data(#"{"version":2,"items":[]}"#.utf8)
        try newer.write(to: copy)
        try pass()
        XCTAssertEqual(try Data(contentsOf: copy), newer)
    }
}

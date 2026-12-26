import CrossBarSessions
import XCTest
@testable import CrossBarKit

@MainActor
final class SessionSyncStoreTests: XCTestCase {
    private let keyA = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa/a0a0a0a0-a0a0-4a0a-8a0a-a0a0a0a0a0a0"
    private let keyB = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb/b0b0b0b0-b0b0-4b0b-8b0b-b0b0b0b0b0b0"
    private let fm = FileManager.default
    private var base: URL!
    private var paths: SessionSyncPaths!

    override func setUp() async throws {
        base = fm.temporaryDirectory.appendingPathComponent("crossbar-sync-store-\(UUID().uuidString)", isDirectory: true)
        paths = SessionSyncPaths(sessionsRoot: base.appendingPathComponent("claude-code-sessions"),
                                 mainLog: base.appendingPathComponent("logs/main.log"),
                                 stateDir: base.appendingPathComponent("state"))
        try fm.createDirectory(at: paths.sessionsRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: paths.mainLog.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? fm.removeItem(at: base) }

    private func makeStore(defaults: UserDefaults? = nil, interval: Duration = .seconds(3600),
                           gate: PassGate? = nil, running: Bool = false,
                           minimumSyncingDisplay: Duration = .zero) -> SessionSyncStore {
        let engine = SessionSyncEngine(paths: paths, isClaudeRunning: {
            await gate?.enter()
            return running
        })
        return SessionSyncStore(engine: engine, sessionsRoot: paths.sessionsRoot,
                                defaults: defaults ?? isolatedDefaults(), interval: interval,
                                minimumSyncingDisplay: minimumSyncingDisplay)
    }

    private func sid(_ n: Int) -> String {
        let d = String(n)
        let r = { (k: Int) in String(repeating: d, count: k) }
        return "local_\(r(8))-\(r(4))-4\(r(3))-8\(r(3))-\(r(12))"
    }

    private func folder(_ key: String) throws -> URL {
        let dir = paths.sessionsRoot.appendingPathComponent(key, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func file(_ key: String, _ id: String) -> URL {
        paths.sessionsRoot.appendingPathComponent(key).appendingPathComponent("\(id).json")
    }

    private func write(_ key: String, _ id: String) throws {
        let json = "{\"sessionId\":\"\(id)\",\"cliSessionId\":\"cli-\(id)\",\"lastActivityAt\":1000,\"title\":\"\(id)\",\"isArchived\":false}"
        try Data(json.utf8).write(to: folder(key).appendingPathComponent("\(id).json"))
    }

    func test_heldSessionsShowConfirmation() async throws {
        let ids = (1...6).map(sid)
        for id in ids { try write(keyA, id) }
        _ = try folder(keyB)
        let store = makeStore()
        await store.runNow()
        guard case .normal = store.status else { return XCTFail("expected normal, got \(store.status)") }

        for id in ids { try fm.removeItem(at: file(keyA, id)) }
        await store.runNow()
        XCTAssertEqual(store.status, .needsConfirmation(count: 6))

        await store.runNow(heldResolution: .restore)
        guard case .normal = store.status else { return XCTFail("expected normal, got \(store.status)") }
        XCTAssertTrue(ids.allSatisfy { fm.fileExists(atPath: file(keyA, $0).path) })
    }

    func test_folderTakingCopiesShowsSyncingForAMomentThenClears() async throws {
        try write(keyA, sid(1)); try write(keyA, sid(2))
        _ = try folder(keyB)
        let store = makeStore(minimumSyncingDisplay: .milliseconds(300))
        await store.runNow()
        XCTAssertEqual(store.folderStates, [keyB: .syncing(count: 2)])
        XCTAssertEqual(store.overall, .syncing(count: 2, accounts: 1))
        XCTAssertEqual(store.syncingFolderCount, 1)
        try await waitUntil("the mark clears once shown long enough") { await store.folderStates.isEmpty }
    }

    func test_folderInAgreementShowsNothing() async throws {
        try write(keyA, sid(1))
        _ = try folder(keyB)
        let store = makeStore()
        await store.runNow()
        XCTAssertEqual(store.folderStates, [:])
        XCTAssertNil(store.overall)
    }

    func test_folderClaudeHoldsOpenWaits() async throws {
        let stale = "{\"sessionId\":\"\(sid(1))\",\"cliSessionId\":\"c\",\"lastActivityAt\":100,\"title\":\"old\",\"isArchived\":false}"
        try Data(stale.utf8).write(to: folder(keyA).appendingPathComponent("\(sid(1)).json"))
        let fresh = "{\"sessionId\":\"\(sid(1))\",\"cliSessionId\":\"c\",\"lastActivityAt\":200,\"title\":\"new\",\"isArchived\":false}"
        try Data(fresh.utf8).write(to: folder(keyB).appendingPathComponent("\(sid(1)).json"))
        let parts = keyA.split(separator: "/")
        let line = "[info] [LocalSessionManager] Initialization succeeded — accountId=\(parts[0]), orgId=\(parts[1]), existingSessions=0\n"
        try Data(line.utf8).write(to: paths.mainLog)

        let store = makeStore(running: true)
        await store.runNow()
        XCTAssertEqual(store.folderStates, [keyA: .waiting(count: 1)])
        XCTAssertEqual(store.overall, .waiting(count: 1))
    }

    func test_footerSaysHowManyAccountsAreSyncing() {
        XCTAssertEqual(SyncStatusFooter.onText(lastChange: nil, syncing: 1), "Syncing sessions to 1 account…")
        XCTAssertEqual(SyncStatusFooter.onText(lastChange: Date(), syncing: 2), "Syncing sessions to 2 accounts…")
        XCTAssertEqual(SyncStatusFooter.onText(lastChange: nil), "Session list sync is on")
    }

    func test_syncMarkTooltips() {
        XCTAssertEqual(SessionSyncMark.tooltip(for: .syncing(count: 1, accounts: 1)), "Syncing 1 session to 1 Claude account…")
        XCTAssertEqual(SessionSyncMark.tooltip(for: .syncing(count: 40, accounts: 2)), "Syncing 40 sessions to 2 Claude accounts…")
        XCTAssertEqual(SessionSyncMark.tooltip(for: .waiting(count: 3)), "3 session changes wait until Claude quits or changes to another account.")
    }

    func test_unfamiliarLayoutShowsUnrecognized() async throws {
        try write(keyA, sid(1))
        for n in 2...4 { try Data("garbage".utf8).write(to: file(keyA, sid(n))) }
        _ = try folder(keyB)
        let store = makeStore()
        await store.runNow()
        XCTAssertEqual(store.status, .unrecognized("only 1 of 4 record files are readable"))
    }

    func test_pausedStoreRunsNothing() async throws {
        try write(keyA, sid(1))
        _ = try folder(keyB)
        let defaults = isolatedDefaults()
        defaults.set(true, forKey: "crossbar.sessionSync.paused")
        let store = makeStore(defaults: defaults)
        XCTAssertTrue(store.isPaused)
        XCTAssertEqual(store.status, .paused)

        await store.runNow()
        XCTAssertEqual(store.status, .paused)
        XCTAssertFalse(fm.fileExists(atPath: file(keyB, sid(1)).path), "no pass ran")

        store.isPaused = false
        XCTAssertFalse(defaults.bool(forKey: "crossbar.sessionSync.paused"))
        for _ in 0..<100 where !fm.fileExists(atPath: file(keyB, sid(1)).path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(fm.fileExists(atPath: file(keyB, sid(1)).path), "resuming runs one pass")
        guard case .normal = store.status else { return XCTFail("expected normal, got \(store.status)") }
    }

    func test_startRunsPassesAndStopEndsThem() async throws {
        try write(keyA, sid(1))
        _ = try folder(keyB)
        let store = makeStore(interval: .milliseconds(50))
        store.start()
        store.start()
        for _ in 0..<100 where !fm.fileExists(atPath: file(keyB, sid(1)).path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(fm.fileExists(atPath: file(keyB, sid(1)).path))

        store.stop()
        try await Task.sleep(for: .milliseconds(100))
        try write(keyA, sid(2))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(fm.fileExists(atPath: file(keyB, sid(2)).path), "no pass runs after stop")
    }

    /// Six sessions in the first account, synced to the second, then removed from the first: the next pass holds them.
    private func makeHeldSessions() throws -> [String] {
        let ids = (1...6).map(sid)
        for id in ids { try write(keyA, id) }
        _ = try folder(keyB)
        return ids
    }

    private func waitUntil(_ what: String, _ condition: () async -> Bool) async throws {
        for _ in 0..<200 where await !condition() { try await Task.sleep(for: .milliseconds(10)) }
        let met = await condition()
        XCTAssertTrue(met, what)
    }

    func test_requestArrivingMidPassRunsQueuedPassWithItsResolution() async throws {
        let ids = try makeHeldSessions()
        let gate = PassGate()
        let store = makeStore(gate: gate)
        await store.runNow()
        for id in ids { try fm.removeItem(at: file(keyA, id)) }

        await gate.arm()
        let first = Task { await store.runNow() }
        try await waitUntil("the first pass is waiting in its Claude check") { await gate.isWaiting }
        let second = Task { await store.runNow(heldResolution: .restore) }
        try await Task.sleep(for: .milliseconds(50))
        await gate.release()
        await first.value
        await second.value

        let calls = await gate.calls
        XCTAssertEqual(calls, 3, "one setup pass, the gated pass and exactly one queued pass")
        XCTAssertTrue(ids.allSatisfy { fm.fileExists(atPath: file(keyA, $0).path) }, "the queued pass restored the sessions")
        guard case .normal = store.status else { return XCTFail("expected normal, got \(store.status)") }
    }

    func test_firstQueuedResolutionWins() async throws {
        let ids = try makeHeldSessions()
        let gate = PassGate()
        let store = makeStore(gate: gate)
        await store.runNow()
        for id in ids { try fm.removeItem(at: file(keyA, id)) }

        await gate.arm()
        let first = Task { await store.runNow() }
        try await waitUntil("the first pass is waiting in its Claude check") { await gate.isWaiting }
        let restore = Task { await store.runNow(heldResolution: .restore) }
        try await Task.sleep(for: .milliseconds(50))
        let delete = Task { await store.runNow(heldResolution: .delete) }
        try await Task.sleep(for: .milliseconds(50))
        await gate.release()
        await first.value
        await restore.value
        await delete.value

        XCTAssertTrue(ids.allSatisfy { fm.fileExists(atPath: file(keyA, $0).path) }, "restore came first, so it was applied")
        XCTAssertTrue(ids.allSatisfy { fm.fileExists(atPath: file(keyB, $0).path) }, "the later delete found nothing held")
    }

    func test_skippedPassKeepsThePreviousStatus() async throws {
        let ids = try makeHeldSessions()
        let store = makeStore()
        await store.runNow()
        for id in ids { try fm.removeItem(at: file(keyA, id)) }
        await store.runNow()
        XCTAssertEqual(store.status, .needsConfirmation(count: 6))

        // Another process (here: another engine) holds the lock while the store runs a pass.
        let gate = PassGate()
        await gate.arm()
        let other = SessionSyncEngine(paths: paths, isClaudeRunning: { await gate.enter(); return false })
        let holder = Task { await other.runPass() }
        try await waitUntil("the other pass holds the lock") { await gate.isWaiting }
        await store.runNow()
        XCTAssertEqual(store.status, .needsConfirmation(count: 6), "a skipped pass says nothing new")
        await gate.release()
        _ = await holder.value
    }

    func test_unopenableLockSkipsPassesUntilFixed() async throws {
        let ids = try makeHeldSessions()
        try fm.createDirectory(at: paths.lockFile, withIntermediateDirectories: true)
        let store = makeStore()
        await store.runNow()
        XCTAssertFalse(fm.fileExists(atPath: file(keyB, ids[0]).path), "no pass ran")

        try fm.removeItem(at: paths.lockFile)
        await store.runNow()
        XCTAssertTrue(fm.fileExists(atPath: file(keyB, ids[0]).path))
    }

    func test_passQueuedBeforePauseIsDropped() async throws {
        let ids = try makeHeldSessions()
        let gate = PassGate()
        let store = makeStore(gate: gate)
        await store.runNow()
        for id in ids { try fm.removeItem(at: file(keyA, id)) }

        await gate.arm()
        let first = Task { await store.runNow() }
        try await waitUntil("the first pass is waiting in its Claude check") { await gate.isWaiting }
        let queued = Task { await store.runNow(heldResolution: .restore) }
        try await Task.sleep(for: .milliseconds(50))
        store.isPaused = true
        await gate.release()
        await first.value
        await queued.value // it returns even though its pass never runs

        let calls = await gate.calls
        XCTAssertEqual(calls, 2, "one setup pass and the gated pass; the queued one was dropped")
        XCTAssertTrue(ids.allSatisfy { !fm.fileExists(atPath: file(keyA, $0).path) }, "nothing was restored")
        XCTAssertEqual(store.status, .paused)
        XCTAssertFalse(store.isRunning)
    }

    func test_resumingKeepsPausedUntilThePassFinishes() async throws {
        _ = try makeHeldSessions()
        let defaults = isolatedDefaults()
        defaults.set(true, forKey: SessionSyncStore.pausedKey)
        let gate = PassGate()
        let store = makeStore(defaults: defaults, gate: gate)
        await gate.arm()

        store.isPaused = false
        try await waitUntil("the resumed pass is waiting in its Claude check") { await gate.isWaiting }
        XCTAssertEqual(store.status, .paused, "no pass has finished yet, so nothing says sync is on")

        await gate.release()
        try await waitUntil("the pass finished") { if case .normal = store.status { true } else { false } }
    }
}

/// Holds one pass inside its Claude check until released; every later check goes straight through.
private actor PassGate {
    private var armed = false
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var calls = 0

    var isWaiting: Bool { continuation != nil }

    func arm() { armed = true }

    func enter() async {
        calls += 1
        guard armed else { return }
        armed = false
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

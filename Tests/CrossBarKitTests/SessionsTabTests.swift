import AppKit
import CrossBarSessions
import SwiftUI
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class SessionsTabTests: QuietWindowTestCase {
    private let keyA = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa/a0a0a0a0-a0a0-4a0a-8a0a-a0a0a0a0a0a0"
    private let keyB = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb/b0b0b0b0-b0b0-4b0b-8b0b-b0b0b0b0b0b0"
    private let fm = FileManager.default
    private var base: URL!
    private var paths: SessionSyncPaths!
    private var claudeConfig: URL { base.appendingPathComponent("claude-config") }
    private var recorder: ActionRecorder!

    override func setUp() async throws {
        try await super.setUp()
        NSApplication.shared.setValue(true, forKey: "accessibilityEnhancedUserInterface")
        base = fm.temporaryDirectory.appendingPathComponent("crossbar-sessions-tab-\(UUID().uuidString)", isDirectory: true)
        paths = SessionSyncPaths(sessionsRoot: base.appendingPathComponent("claude-code-sessions"),
                                 mainLog: base.appendingPathComponent("logs/main.log"),
                                 stateDir: base.appendingPathComponent("state"))
        try fm.createDirectory(at: paths.sessionsRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: paths.mainLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        recorder = ActionRecorder()
    }

    override func tearDown() async throws {
        NSApplication.shared.setValue(false, forKey: "accessibilityEnhancedUserInterface")
        try? fm.removeItem(at: base)
        try await super.tearDown()
    }

    // MARK: Fixtures

    private func listStore(alive: Bool = false) -> SessionListStore {
        let sources = SessionCatalogSources(desktopSessionsRoot: paths.sessionsRoot, claudeConfigDir: claudeConfig,
                                            codexHome: base.appendingPathComponent("codex"))
        return SessionListStore(catalog: SessionCatalog(sources: sources, isProcessAlive: { _ in alive }, openPaths: { [] }))
    }

    private func syncStore(gate: PassGate? = nil) -> SessionSyncStore {
        SessionSyncStore(engine: SessionSyncEngine(paths: paths, isClaudeRunning: {
            await gate?.enter()
            return false
        }),
        paths: paths, interval: .seconds(3600))
    }

    private func sid(_ n: Int) -> String {
        let d = String(n)
        let r = { (k: Int) in String(repeating: d, count: k) }
        return "local_\(r(8))-\(r(4))-4\(r(3))-8\(r(3))-\(r(12))"
    }

    private func file(_ key: String, _ id: String) -> URL {
        paths.sessionsRoot.appendingPathComponent(key).appendingPathComponent("\(id).json")
    }

    private func write(_ key: String, _ id: String, title: String? = nil, cwd: String? = nil, last: Int = 1000) throws {
        let dir = paths.sessionsRoot.appendingPathComponent(key, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var json = "{\"sessionId\":\"\(id)\",\"cliSessionId\":\"cli-\(id)\",\"lastActivityAt\":\(last),\"title\":\"\(title ?? id)\",\"isArchived\":false"
        if let cwd { json += ",\"cwd\":\"\(cwd)\"" }
        try Data((json + "}").utf8).write(to: dir.appendingPathComponent("\(id).json"))
    }

    /// Sessions removed from one account at once, so the next pass holds them for a decision.
    private func holdSessions() async throws -> (store: SessionSyncStore, ids: [String]) {
        let ids = (1...6).map(sid)
        for id in ids { try write(keyA, id) }
        try fm.createDirectory(at: paths.sessionsRoot.appendingPathComponent(keyB), withIntermediateDirectories: true)
        let store = syncStore()
        await store.runNow()
        for id in ids { try fm.removeItem(at: file(keyA, id)) }
        await store.runNow()
        XCTAssertEqual(store.status, .needsConfirmation(count: 6))
        return (store, ids)
    }

    // MARK: Accessibility

    private func nodes(in element: Any) -> [NSObject] {
        guard let node = element as? NSObject else { return [] }
        let children = node.value(forKey: "accessibilityChildren") as? [Any] ?? []
        return [node] + children.flatMap { nodes(in: $0) }
    }

    private func texts(in element: Any) -> [String] {
        nodes(in: element).flatMap { node in
            ["accessibilityValue", "accessibilityLabel"].compactMap { (node.value(forKey: $0) as? String).flatMap { $0.isEmpty ? nil : $0 } }
        }
    }

    /// Whether some text of the tree contains `part`: a row is one button whose label joins its texts.
    private func shows(_ part: String, in host: NSView) -> Bool { texts(in: host).contains { $0.contains(part) } }

    /// A plain button or a link-style one whose label (or, for a row, its joined texts) contains `label`.
    private func button(_ label: String, in host: NSView) -> NSObject? {
        let roles = [NSAccessibility.Role.button.rawValue, NSAccessibility.Role.link.rawValue]
        return nodes(in: host).first { node in
            roles.contains(node.value(forKey: "accessibilityRole") as? String ?? "") && texts(in: node).contains { $0.contains(label) }
        }
    }

    private func press(_ node: NSObject) { node.perform(NSSelectorFromString("accessibilityPerformPress")) }

    private func render(_ view: some View, list: SessionListStore? = nil, sync: SessionSyncStore? = nil) -> NSView {
        let environment = view
            .environment(\.sessionActions, recorder.actions)
            .environment(list)
            .environment(sync)
            .environment(PopoverState())
        let shown = show(environment, in: .titled, size: CGSize(width: PanelMetrics.width, height: 500))
        addTeardownBlock { @MainActor in shown.window.close() }
        return shown.host
    }

    // MARK: Tests

    func test_sessionsAreListedNewestFirstWithFolderAndTitle() async throws {
        try write(keyA, sid(1), title: "Older one", cwd: "/work/old", last: 1_000_000)
        try write(keyA, sid(2), title: "Newer one", cwd: "/work/new", last: 2_000_000)
        let host = render(SessionsTabView(), list: listStore())
        try await waitUntil { shows("Newer one", in: host) }
        let all = texts(in: host)
        let newer = try XCTUnwrap(all.firstIndex { $0.contains("Newer one") })
        let older = try XCTUnwrap(all.firstIndex { $0.contains("Older one") })
        XCTAssertLessThan(newer, older)
        XCTAssertTrue(all[newer].contains("new"), "\(all)")
        XCTAssertFalse(all[newer].contains("/work/new"), "short folder name only: \(all)")
        XCTAssertFalse(shows("Running", in: host))
    }

    func test_folderNamerUsesLastComponentAndDisambiguatesCollisions() {
        let names = SessionFolderNamer.shortNames(for: [
            "/Users/dev/Code/CrossBar",
            "/Users/dev/Code/JBL",
            "/Users/dev/work/app",
            "/Users/dev/personal/app",
            nil
        ])
        XCTAssertEqual(names["/Users/dev/Code/CrossBar"], "CrossBar")
        XCTAssertEqual(names["/Users/dev/Code/JBL"], "JBL")
        XCTAssertEqual(names["/Users/dev/work/app"], "work/app")
        XCTAssertEqual(names["/Users/dev/personal/app"], "personal/app")
    }

    func test_grouperBuildsCustomHierarchies() {
        let now = Date()
        let sessions = [
            SessionSummary(tool: .antigravity, sessionID: "s1", title: "AG 1",
                           projectPath: "/Users/dev/Code/CrossBar", lastActivity: now, isRunning: true),
            SessionSummary(tool: .claudeCode, sessionID: "s2", title: "CC 1",
                           projectPath: "/Users/dev/Code/CrossBar", lastActivity: now.addingTimeInterval(-60), isRunning: false),
            SessionSummary(tool: .codex, sessionID: "s3", title: "CX 1",
                           projectPath: "/Users/dev/Code/JBL", lastActivity: now.addingTimeInterval(-120), isRunning: false)
        ]
        let folderNames = SessionFolderNamer.shortNames(for: sessions.map(\.projectPath))

        let byProjectProvider = SessionGrouper.group(
            sessions: sessions,
            options: SessionsViewOptions(groupByProject: true, groupByProvider: true),
            folderNames: folderNames
        )
        XCTAssertEqual(byProjectProvider.map(\.title), ["CrossBar", "JBL"])
        XCTAssertEqual(byProjectProvider[0].children.map(\.title), ["Antigravity", "Claude Code"])
        XCTAssertEqual(byProjectProvider[0].totalCount, 2)
        XCTAssertEqual(byProjectProvider[1].children.map(\.title), ["Codex"])
    }

    func test_devicesAreTheOutermostGroupsAndThisMacIsFirst() {
        func session(_ id: String, _ device: SessionDevice?, ago: TimeInterval) -> SessionSummary {
            SessionSummary(tool: .codex, sessionID: id, title: id, projectPath: "/Users/dev/Code/CrossBar",
                           lastActivity: Date(timeIntervalSinceNow: -ago), isRunning: false, device: device)
        }
        let mini = SessionDevice(id: "m2", name: "Mac mini"), air = SessionDevice(id: "m3", name: "MacBook Air")
        let sessions = [session("a", mini, ago: 1), session("b", air, ago: 2), session("c", nil, ago: 3), session("d", mini, ago: 4)]
        let nodes = SessionGrouper.group(
            sessions: sessions, options: SessionsViewOptions(groupByDevice: true, groupByProject: true),
            folderNames: SessionFolderNamer.shortNames(for: sessions.map(\.projectPath)))
        XCTAssertEqual(nodes.map(\.title), ["This Mac", "Mac mini", "MacBook Air"])
        XCTAssertEqual(nodes.map(\.totalCount), [1, 2, 1])
        XCTAssertEqual(nodes[1].children.map(\.title), ["CrossBar"])
        XCTAssertEqual(Set(nodes.map(\.id)).count, 3)
    }

    func test_sessionsOfAnotherMacAreUnderItsNameOrCarryIt() async throws {
        try write(keyA, sid(1), title: "Here", last: 1_000_000)
        let list = listStore()
        let mini = SessionDevice(id: "m2", name: "Mac mini")
        let there = SessionSummary(tool: .codex, sessionID: "t", title: "There", projectPath: "/work/app",
                                   lastActivity: Date(timeIntervalSince1970: 2_000), isRunning: true, device: mini)
        list.setOtherMacs([OtherMacSessions(isOnline: true, told: 1, sessions: [there])])
        await list.reload()
        let defaults = isolatedDefaults()
        let grouped = render(SessionsTabView().defaultAppStorage(defaults), list: list)
        try await waitUntil { shows("There", in: grouped) }
        XCTAssertNotNil(button("This Mac", in: grouped))
        XCTAssertNotNil(button("Mac mini", in: grouped))
        XCTAssertFalse(texts(in: grouped).contains { $0.contains("There") && $0.contains("Mac mini") })

        defaults.set(false, forKey: SessionsViewOptions.groupByDeviceKey)
        let flat = render(SessionsTabView().defaultAppStorage(defaults), list: list)
        try await waitUntil { texts(in: flat).contains { $0.contains("There") && $0.contains("Mac mini") } }
        XCTAssertFalse(texts(in: flat).contains { $0.contains("Here") && $0.contains("Mac") }, "\(texts(in: flat))")

        list.setOtherMacs([])
        defaults.set(true, forKey: SessionsViewOptions.groupByDeviceKey)
        let alone = render(SessionsTabView().defaultAppStorage(defaults), list: list)
        try await waitUntil { shows("Here", in: alone) }
        XCTAssertNil(button("This Mac", in: alone), "one Mac needs no groups")
    }

    /// All rows of a group at once made opening the tab, and each frame of the panel's morph, slow.
    func test_aGroupBuildsOnlyTheRowsInView() async throws {
        for n in 0..<50 {
            try write(keyA, String(format: "local_00000000-0000-4000-8000-%012d", n), title: "Row \(n).", last: 1_000_000 + n)
        }
        let defaults = isolatedDefaults()
        defaults.set(true, forKey: SessionsViewOptions.groupByProviderKey)
        let list = listStore()
        let host = render(ScrollView { SessionsTabView().defaultAppStorage(defaults) }, list: list)
        try await waitUntil { shows("Row 49.", in: host) }
        XCTAssertEqual(list.sessions.count, 50)
        XCTAssertNotNil(button("Claude Code", in: host))
        XCTAssertFalse(shows("Row 0.", in: host))
    }

    func test_foldedGroupsDoNotReadTheWholeHistory() async throws {
        for n in 0..<160 {
            try write(keyA, String(format: "local_00000000-0000-4000-8000-%012d", n), last: 1_000_000 + n)
        }
        let defaults = isolatedDefaults()
        defaults.set(true, forKey: SessionsViewOptions.groupByProviderKey)
        let list = listStore()
        let host = render(ScrollView { SessionsTabView().defaultAppStorage(defaults) }, list: list)
        try await waitUntil { button("Claude Code", in: host) != nil }
        XCTAssertEqual(list.sessions.count, 50)

        press(try XCTUnwrap(button("Claude Code", in: host)))
        try await waitUntil { list.sessions.count == 100 }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(list.sessions.count, 100, "one page once the end of the list is in view")

        for count in [150, 160] {
            try await waitUntil { button("Show Older Sessions", in: host) != nil }
            press(try XCTUnwrap(button("Show Older Sessions", in: host)))
            try await waitUntil { list.sessions.count == count }
        }
        try await waitUntil { button("Show Older Sessions", in: host) == nil }
    }

    func test_emptyListShowsEmptyState() async throws {
        let host = render(SessionsTabView(), list: listStore())
        try await waitUntil { texts(in: host).contains("No sessions on this Mac yet.") }
        let bare = render(SessionsTabView())
        try await waitUntil { texts(in: bare).contains("No sessions on this Mac yet.") }
        XCTAssertFalse(texts(in: bare).contains { $0.hasPrefix("Session list sync") }, "no store, no footer")
    }

    func test_runningSessionShowsRunning() async throws {
        try write(keyA, sid(1), title: "Live one", last: 1_000_000)
        let sessionsDir = claudeConfig.appendingPathComponent("sessions", isDirectory: true)
        try fm.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        try Data("{\"pid\":4242,\"sessionId\":\"cli-\(sid(1))\"}".utf8).write(to: sessionsDir.appendingPathComponent("a.json"))
        let host = render(SessionsTabView(), list: listStore(alive: true))
        try await waitUntil { shows("Running", in: host) }
    }

    func test_rowIsNotAButtonAndItsMenuCopiesTheResumeCommand() async throws {
        try write(keyA, sid(1), title: "Copy me", cwd: "/work/a", last: 1_000_000)
        let list = listStore()
        let host = render(SessionsTabView(), list: list)
        try await waitUntil { shows("Copy me", in: host) }
        XCTAssertNil(button("Copy me", in: host), "a click on the row does nothing")
        XCTAssertTrue(recorder.copied.isEmpty)

        // The context menu is not reachable through accessibility, so its action is called directly.
        let session = try XCTUnwrap(list.sessions.first)
        SessionRow.copyResumeCommand(session, using: recorder.actions)
        XCTAssertEqual(recorder.copied, ["cd '/work/a' && claude --resume cli-\(sid(1))"])
    }

    func test_footerSaysNothingWhileTheListsAgree() async throws {
        try write(keyA, sid(1))
        try fm.createDirectory(at: paths.sessionsRoot.appendingPathComponent(keyB), withIntermediateDirectories: true)
        let store = syncStore()
        await store.runNow()
        let host = render(SyncStatusFooter(store: store))
        try await waitUntil { store.syncingFolderCount == 0 && texts(in: host).isEmpty }
        XCTAssertEqual(store.status, .normal)
    }

    func test_footerExplainsAnUnrecognizedLayout() async throws {
        try write(keyA, sid(1))
        for n in 2...4 { try Data("garbage".utf8).write(to: file(keyA, sid(n))) }
        try fm.createDirectory(at: paths.sessionsRoot.appendingPathComponent(keyB), withIntermediateDirectories: true)
        let stopped = syncStore()
        await stopped.runNow()
        let stoppedHost = render(SyncStatusFooter(store: stopped))
        try await waitUntil { texts(in: stoppedHost).contains("only 1 of 4 record files are readable") }
        XCTAssertTrue(texts(in: stoppedHost).contains("Session sync stopped."))
    }

    func test_footerAsksForAnUpdateWhenANewerVersionSavedTheSyncState() async throws {
        try write(keyA, sid(1))
        let stateDir = paths.lockFile.deletingLastPathComponent()
        try fm.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try Data(#"{"version":2,"known":{}}"#.utf8).write(to: stateDir.appendingPathComponent("state.json"))
        let store = syncStore()
        await store.runNow()
        XCTAssertEqual(store.status, .needsUpdate)
        let host = render(SyncStatusFooter(store: store))
        try await waitUntil { texts(in: host) == ["Session sync stopped. Update CrossBar."] }
    }

    func test_confirmationButtonsResolveHeldSessions() async throws {
        // Bring Back needs no question and puts the sessions back.
        let held = try await holdSessions()
        let host = render(SyncStatusFooter(store: held.store))
        try await waitUntil {
            texts(in: host).contains("6 sessions disappeared from one account at once.")
        }
        XCTAssertNotNil(button("Delete Everywhere", in: host))
        press(try XCTUnwrap(button("Bring Back", in: host)))
        try await waitUntil { held.ids.allSatisfy { fm.fileExists(atPath: file(keyA, $0).path) } }
        XCTAssertTrue(recorder.deleteQuestions.isEmpty)
    }

    func test_deleteEverywhereAsksFirst() async throws {
        let held = try await holdSessions()
        let host = render(SyncStatusFooter(store: held.store))
        try await waitUntil { button("Delete Everywhere", in: host) != nil }

        recorder.confirmDelete = false
        press(try XCTUnwrap(button("Delete Everywhere", in: host)))
        try await waitUntil { recorder.deleteQuestions == [6] }
        XCTAssertEqual(held.store.status, .needsConfirmation(count: 6), "Cancel changes nothing")
        XCTAssertTrue(held.ids.allSatisfy { fm.fileExists(atPath: file(keyB, $0).path) })

        recorder.confirmDelete = true
        // The first press has to be over.
        try await waitUntil { button("Delete Everywhere", in: host)?.value(forKey: "accessibilityEnabled") as? Bool == true }
        press(try XCTUnwrap(button("Delete Everywhere", in: host)))
        try await waitUntil { held.ids.allSatisfy { !fm.fileExists(atPath: file(keyB, $0).path) } }
        XCTAssertEqual(recorder.deleteQuestions, [6, 6])
        XCTAssertTrue(held.ids.allSatisfy { !fm.fileExists(atPath: file(keyA, $0).path) })
    }

    func test_confirmationButtonsWaitWhileAnyPassRuns() async throws {
        let gate = PassGate()
        let ids = (1...6).map(sid)
        for id in ids { try write(keyA, id) }
        try fm.createDirectory(at: paths.sessionsRoot.appendingPathComponent(keyB), withIntermediateDirectories: true)
        let store = syncStore(gate: gate)
        await store.runNow()
        for id in ids { try fm.removeItem(at: file(keyA, id)) }
        await store.runNow()
        XCTAssertEqual(store.status, .needsConfirmation(count: 6))
        let host = render(SyncStatusFooter(store: store))
        func enabled(_ label: String) -> Bool? {
            button(label, in: host).flatMap { $0.value(forKey: "accessibilityEnabled") as? Bool }
        }
        try await waitUntil { enabled("Bring Back") == true && enabled("Delete Everywhere") == true }

        await gate.arm()
        let pass = Task { await store.runNow() }
        try await waitUntil { store.isRunning }
        try await waitUntil { enabled("Bring Back") == false && enabled("Delete Everywhere") == false }

        await gate.release()
        await pass.value
        XCTAssertFalse(store.isRunning)
        try await waitUntil { enabled("Bring Back") == true && enabled("Delete Everywhere") == true }
    }

    func test_showProjectInFinderOpensTheClosestFolderThatIsLeft() throws {
        let existing = base.appendingPathComponent("project", isDirectory: true)
        try fm.createDirectory(at: existing, withIntermediateDirectories: true)
        for path in [existing.path, existing.appendingPathComponent("gone/deeper").path, nil] {
            SessionRow.showInFinder(SessionSummary(
                tool: .codex, sessionID: "x", title: "t", projectPath: path, lastActivity: Date(), isRunning: false),
            using: recorder.actions)
        }
        XCTAssertEqual(recorder.revealed.map(\.standardizedFileURL.path), [existing, existing].map(\.standardizedFileURL.path))
    }
}

@MainActor
private final class ActionRecorder {
    var copied: [String] = []
    var revealed: [URL] = []
    var deleteQuestions: [Int] = []
    var confirmDelete = false

    var actions: SessionsTabActions {
        SessionsTabActions(
            copy: { [self] in copied.append($0) },
            showInFinder: { [self] in revealed.append($0) },
            confirmDelete: { [self] count in deleteQuestions.append(count); return confirmDelete })
    }
}

/// Holds one pass inside its Claude check until released; every later check goes straight through.
private actor PassGate {
    private var armed = false
    private var continuation: CheckedContinuation<Void, Never>?

    func arm() { armed = true }

    func enter() async {
        guard armed else { return }
        armed = false
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

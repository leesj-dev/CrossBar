import AppKit
import CrossBarSessions
import SwiftUI
import XCTest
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

    func test_deleteConfirmationNamesTheRealDestination() {
        XCTAssertEqual(SessionsTabActions.deleteMessage(count: 6),
                       "Delete 6 sessions from every account? They are moved to CrossBar's session-sync/trash folder, not erased.")
    }

    // MARK: Fixtures

    private func listStore(alive: Bool = false) -> SessionListStore {
        let sources = SessionCatalogSources(desktopSessionsRoot: paths.sessionsRoot, claudeConfigDir: claudeConfig,
                                            codexHome: base.appendingPathComponent("codex"))
        return SessionListStore(catalog: SessionCatalog(sources: sources, isProcessAlive: { _ in alive }, openPaths: { [] }))
    }

    private func syncStore(defaults: UserDefaults? = nil, gate: PassGate? = nil) -> SessionSyncStore {
        SessionSyncStore(engine: SessionSyncEngine(paths: paths, isClaudeRunning: {
                             await gate?.enter()
                             return false
                         }),
                         sessionsRoot: paths.sessionsRoot, defaults: defaults ?? isolatedDefaults(), interval: .seconds(3600))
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

    private func render<V: View>(_ view: V, list: SessionListStore? = nil, sync: SessionSyncStore? = nil) -> NSView {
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
            SessionSummary(id: "1", tool: .antigravity, sessionID: "s1", title: "AG 1",
                           projectPath: "/Users/dev/Code/CrossBar", lastActivity: now, isRunning: true),
            SessionSummary(id: "2", tool: .claudeCode, sessionID: "s2", title: "CC 1",
                           projectPath: "/Users/dev/Code/CrossBar", lastActivity: now.addingTimeInterval(-60), isRunning: false),
            SessionSummary(id: "3", tool: .codex, sessionID: "s3", title: "CX 1",
                           projectPath: "/Users/dev/Code/JBL", lastActivity: now.addingTimeInterval(-120), isRunning: false),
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

    func test_pathShortensOnlyTheHomeComponent() {
        XCTAssertEqual(SessionRow.displayPath("/Users/a/code/x", home: "/Users/a"), "~/code/x")
        XCTAssertEqual(SessionRow.displayPath("/Users/a", home: "/Users/a"), "~")
        XCTAssertEqual(SessionRow.displayPath("/Users/ab/code", home: "/Users/a"), "/Users/ab/code")
        XCTAssertEqual(SessionRow.displayPath("/work/a", home: "/Users/a"), "/work/a")
    }

    func test_footerShowsEachStatus() async throws {
        // Sync is on, with a change to report once a pass has copied a session.
        try write(keyA, sid(1))
        try fm.createDirectory(at: paths.sessionsRoot.appendingPathComponent(keyB), withIntermediateDirectories: true)
        let on = syncStore()
        let onHost = render(SyncStatusFooter(store: on))
        try await waitUntil { texts(in: onHost).contains("Session list sync is on") }
        XCTAssertNotNil(button("Pause", in: onHost))
        await on.runNow()
        try await waitUntil { texts(in: onHost).contains { $0.hasPrefix("Session list sync is on · last change ") } }

        // Pause and Resume switch the setting.
        press(try XCTUnwrap(button("Pause", in: onHost)))
        try await waitUntil { on.isPaused }
        try await waitUntil { texts(in: onHost).contains("Session list sync is paused") }
        press(try XCTUnwrap(button("Resume", in: onHost)))
        try await waitUntil { !on.isPaused }
    }

    func test_footerExplainsAnUnrecognizedLayout() async throws {
        try write(keyA, sid(1))
        for n in 2...4 { try Data("garbage".utf8).write(to: file(keyA, sid(n))) }
        try fm.createDirectory(at: paths.sessionsRoot.appendingPathComponent(keyB), withIntermediateDirectories: true)
        let stopped = syncStore()
        await stopped.runNow()
        let stoppedHost = render(SyncStatusFooter(store: stopped))
        try await waitUntil { texts(in: stoppedHost).contains("only 1 of 4 record files are readable") }
        XCTAssertTrue(texts(in: stoppedHost).contains(
            "Session list sync stopped: Claude's session folders are not in a shape CrossBar knows."))
        XCTAssertNil(button("Pause", in: stoppedHost))
        XCTAssertNil(button("Resume", in: stoppedHost))
    }

    func test_pausedFooterOffersResume() async throws {
        let defaults = isolatedDefaults()
        defaults.set(true, forKey: SessionSyncStore.pausedKey)
        let host = render(SyncStatusFooter(store: syncStore(defaults: defaults)))
        try await waitUntil { texts(in: host).contains("Session list sync is paused") }
        XCTAssertNotNil(button("Resume", in: host))
    }

    func test_confirmationButtonsResolveHeldSessions() async throws {
        // Bring Back needs no question and puts the sessions back.
        let held = try await holdSessions()
        let host = render(SyncStatusFooter(store: held.store))
        try await waitUntil {
            texts(in: host).contains("6 sessions disappeared from one account at once. Delete them everywhere, or bring them back?")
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

    func test_showProjectInFinderOnlyForAnExistingFolder() async throws {
        let existing = base.appendingPathComponent("project", isDirectory: true)
        try fm.createDirectory(at: existing, withIntermediateDirectories: true)
        try write(keyA, sid(1), title: "Has folder", cwd: existing.path, last: 3_000_000)
        try write(keyA, sid(2), title: "Gone folder", cwd: base.appendingPathComponent("missing").path, last: 2_000_000)
        try write(keyA, sid(3), title: "No folder", last: 1_000_000)
        let host = render(SessionsTabView(), list: listStore())
        try await waitUntil { shows("No folder", in: host) }

        // The context menu is not reachable through accessibility, so the row's own decision is checked directly.
        let has = SessionSummary(id: "x", tool: .claudeCode, sessionID: "x", title: "t", projectPath: existing.path, lastActivity: Date(), isRunning: false)
        XCTAssertTrue(SessionRow.canShowInFinder(has))
        XCTAssertFalse(SessionRow.canShowInFinder(SessionSummary(id: "y", tool: .codex, sessionID: "y", title: "t", projectPath: base.appendingPathComponent("missing").path, lastActivity: Date(), isRunning: false)))
        XCTAssertFalse(SessionRow.canShowInFinder(SessionSummary(id: "z", tool: .codex, sessionID: "z", title: "t", projectPath: nil, lastActivity: Date(), isRunning: false)))
        SessionRow.showInFinder(has, using: recorder.actions)
        XCTAssertEqual(recorder.revealed, [existing])
    }

    func test_sessionsMaxHeightFitsThirteenWholeRows() async throws {
        for i in 1...13 {
            try write(keyA, sid(i), title: "Session \(i)", cwd: "/work/proj", last: i * 1000)
        }
        let defaults = isolatedDefaults()
        let store = listStore()
        let container = AppContainer.forTesting(accounts: AccountStore(defaults: defaults, vault: InMemoryCredentialVault()), defaults: defaults)
        let view = PopoverScrollView {
            SessionsTabView()
                .padding(.horizontal, PanelMetrics.margin)
                .padding(.vertical, DashboardContentView.barGap)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .panelBars(opaqueFooter: true) {
            PopoverTopBar(screen: .dashboard)
        } bottom: {
            PopoverFooter(screen: .dashboard)
        }
        .environment(\.sessionActions, recorder.actions)
        .environment(store)
        .environment(container)
        .environment(container.layout)
        .environment(container.popover)
        .environment(container.dataStore)
        let shown = show(view, in: .borderless, size: CGSize(width: PanelMetrics.width, height: 1000))
        addTeardownBlock { @MainActor in shown.window.close() }
        try await waitUntil { self.shows("Session 13", in: shown.host) }
        try await Task.sleep(for: .milliseconds(100))
        let page = try XCTUnwrap(scrollViews(in: shown.host).first)
        let docH = try XCTUnwrap(page.documentView?.frame.height)
        let thirteenRowsTotal = docH + page.contentInsets.top + page.contentInsets.bottom
        XCTAssertLessThanOrEqual(thirteenRowsTotal, PanelHeightController.sessionsMaxHeight)
        XCTAssertGreaterThan(PanelHeightController.sessionsMaxHeight - thirteenRowsTotal, -1)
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

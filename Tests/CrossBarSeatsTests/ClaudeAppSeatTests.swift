import CrossBarSessions
import Foundation
import os
import SQLite3
import XCTest
@testable import CrossBarSeats

private let accountA = "aaaaaaaa-0000-4000-8000-00000000000a"
private let orgA = "aaaaaaaa-0000-4000-8000-0000000000fa"
private let accountB = "bbbbbbbb-0000-4000-8000-00000000000b"
private let orgB = "bbbbbbbb-0000-4000-8000-0000000000fb"
private let identityA = "\(accountA)/\(orgA)"
private let identityB = "\(accountB)/\(orgB)"
private let keyA = SeatApp.claudeApp.key(identityA)
private let keyB = SeatApp.claudeApp.key(identityB)
private let claudePath = "/Applications/Claude.app/Contents/MacOS/Claude"

private func loadedLine(_ account: String, _ org: String) -> String {
    "[info] [LocalSessionManager] Initialization succeeded — accountId=\(account), orgId=\(org)\n"
}

private func logoutLine(_ time: String, involuntary: Bool) -> String {
    "\(time) [info] [signin] window 1 at the logout page (involuntary=1: \(involuntary ? "yes" : "no"); allSessions: no)\n"
}

private func append(_ text: String, to log: URL) throws {
    let handle = try FileHandle(forWritingTo: log)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(text.utf8))
}

final class ClaudeAppSeatTests: XCTestCase {
    private var home: TestHome!
    private var desktop: FakeApp!
    private var processes: FakeProcesses!
    private var store: FileSignInStore!

    private var paths: ClaudeAppPaths { ClaudeAppPaths(home: home.url) }
    private var signIns: URL { home.url.appendingPathComponent("SignIns") }

    override func setUpWithError() throws {
        home = TestHome()
        processes = FakeProcesses()
        store = FileSignInStore(root: signIns)
        try write(Data(#"{"theme":"dark"}"#.utf8), to: paths.config)
        try write(Data(), to: paths.log)
        try createCookieDatabase()
        run(true)
    }

    override func tearDown() { home.tearDown() }

    /// On open the app logs the account its settings file names, as the real one does once the account has
    /// loaded. `loads` overrides that, for an app that comes back as another account.
    private func run(_ running: Bool, loads: String? = nil, refusesSession: Bool = false) {
        desktop = FakeApp(running: running)
        processes.set(running ? [.fake(500, claudePath)] : [])
        let paths = paths
        // Only the first time: an app that is opened again after a failure loads what it finds.
        let first = OSAllocatedUnfairLock(initialState: true)
        desktop.onOpen {
            let isFirst = first.withLock { value in defer { value = false }; return value }
            if refusesSession, isFirst {
                try? append("2026-12-14 23:25:48 [info] Starting app {\n" + logoutLine("2026-12-14 23:25:49", involuntary: true), to: paths.log)
                return
            }
            let config = object(try? Data(contentsOf: paths.config))
            // Signed out: the app shows its sign-in screen and loads no account.
            guard let account = (isFirst ? loads : nil) ?? config["lastKnownAccountUuid"] as? String else { return }
            try? append(loadedLine(account, account == accountA ? orgA : orgB), to: paths.log)
        }
    }

    private func seat(store: (any SavedSignInStore)? = nil, entrypoints: Set<String> = []) -> ClaudeAppSeat {
        ClaudeAppSeat(
            paths: paths, desktop: desktop, processes: processes,
            sessions: ClaudeCodeSessions(folder: home.url.appendingPathComponent(".claude/sessions"), processes: processes),
            activity: FakeActivity(entrypoints: entrypoints), store: store ?? self.store,
            journal: home.journal, timing: .test, now: { Date() })
    }

    // MARK: Fixtures

    private func execute(_ sql: String) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(paths.cookies.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }

    private func createCookieDatabase() throws {
        try execute("""
        CREATE TABLE meta (key TEXT NOT NULL UNIQUE PRIMARY KEY, value TEXT);
        INSERT INTO meta VALUES ('version', '24');
        CREATE TABLE cookies (host_key TEXT NOT NULL, name TEXT NOT NULL, path TEXT NOT NULL,
            encrypted_value BLOB NOT NULL, expires_utc INTEGER NOT NULL);
        INSERT INTO cookies VALUES ('.example.com', 'other', '/', x'01', 13400000000000000);
        """)
    }

    private func cookies() throws -> [String] {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(paths.cookies.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT host_key || ':' || name || ':' || hex(encrypted_value) FROM cookies ORDER BY 1", -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        var rows: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW { rows.append(String(cString: sqlite3_column_text(statement, 0))) }
        return rows
    }

    /// Signs the app in the way it leaves its files once the account has loaded. `configOrg` is what the
    /// settings name, when that differs from what loaded.
    private func signIn(
        _ account: String, _ org: String, session: String, token: String, orgCookie: String? = nil,
        configOrg: String?? = .none, logs: Bool = true
    ) throws {
        var config = config
        config["lastKnownAccountUuid"] = account
        config["oauth:tokenCacheV2"] = token
        config["lastActiveOrgUuid"] = configOrg ?? org
        try write(json(config), to: paths.config)
        try execute("""
        DELETE FROM cookies WHERE host_key IN ('claude.ai', '.claude.ai');
        INSERT INTO cookies VALUES ('.claude.ai', 'sessionKey', '/', x'\(session)', 13400000000000000);
        INSERT INTO cookies VALUES ('claude.ai', 'lastActiveOrg', '/', x'\(orgCookie ?? session + "00")', 13400000000000000);
        """)
        if logs { try append(loadedLine(account, org), to: paths.log) }
    }

    /// A has a copy and B is signed in.
    private func signInBoth() async throws {
        try signIn(accountA, orgA, session: "AA", token: "token-a")
        try await seat().capture()
        try signIn(accountB, orgB, session: "BB", token: "token-b")
    }

    private var config: [String: Any] { object(try? Data(contentsOf: paths.config)) }
    private var token: String? { config["oauth:tokenCacheV2"] as? String }

    private func logTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    // MARK: Who is signed in

    func test_unreadableSessionsRefuseThePlanAndSignIn() async throws {
        try await signInBoth()
        try write(Data(), to: home.url.appendingPathComponent(".claude/sessions"))
        let plan = await seat().plan(keyA)
        XCTAssertNotNil(plan.refusal)
        await assertRefused(try await seat().beginSignIn(keyA, ending: .upTo(0)), "Try again")
        XCTAssertTrue(desktop.quits.isEmpty)
    }

    func test_noPermissionToQuitClaudeWithNoSessions() async throws {
        try await signInBoth()
        do {
            _ = try await seat().change(to: keyA, ending: .none)
            XCTFail("Unexpected change")
        } catch let error as SessionsRunning {
            XCTAssertEqual(error.plan.runningSessions, 0)
        }
        XCTAssertTrue(desktop.quits.isEmpty)
        XCTAssertEqual(token, "token-b")
    }

    func test_recountsBeforeQuitting() async throws {
        try await signInBoth()
        try write(json(["pid": 10, "entrypoint": "claude-desktop"]), to: home.url.appendingPathComponent(".claude/sessions/10.json"))
        processes.setAfterNextLook([.fake(500, claudePath), .fake(10, "/x/claude", parent: 500)])
        do {
            try await home.controller(seat()).change(.claudeApp, to: keyA, ending: .upTo(0))
            XCTFail("A session started after the plan")
        } catch let error as SessionsRunning {
            XCTAssertEqual(error.plan.runningSessions, 1)
        }
        XCTAssertTrue(desktop.quits.isEmpty)
    }

    func test_signInRecountsBeforeQuitting() async throws {
        try await signInBoth()
        try write(json(["pid": 10, "entrypoint": "claude-desktop"]), to: home.url.appendingPathComponent(".claude/sessions/10.json"))
        processes.setAfterNextLook([.fake(500, claudePath), .fake(10, "/x/claude", parent: 500)])
        let controller = home.controller(seat())
        do {
            try await controller.beginSignIn(.claudeApp, keyA, ending: .upTo(0))
            XCTFail("A session started after the plan")
        } catch let error as SessionsRunning {
            XCTAssertEqual(error.plan.runningSessions, 1)
            XCTAssertEqual(error.plan.account, keyA)
        }
        XCTAssertTrue(desktop.quits.isEmpty)
        try await controller.beginSignIn(.claudeApp, keyA, ending: .upTo(1))
        XCTAssertEqual(desktop.quits, [500])
    }

    func test_settingsLinkAndModeAreKept() async throws {
        try await signInBoth()
        let target = home.url.appendingPathComponent("settings")
        try FileManager.default.moveItem(at: paths.config, to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: target.path)
        try FileManager.default.createSymbolicLink(at: paths.config, withDestinationURL: target)
        _ = try await seat().change(to: keyA, ending: .upTo(0))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: paths.config.path), target.path)
        XCTAssertEqual(object(try Data(contentsOf: target))["lastKnownAccountUuid"] as? String, accountA)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int, 0o640)
    }

    func test_stateNamesTheAccountOfTheSettings() async throws {
        try signIn(accountA, orgA, session: "AA", token: "token-a")
        let state = await seat().inspect()
        XCTAssertEqual(state.current, [keyA])
        XCTAssertEqual(state.ready, [keyA])
        XCTAssertNil(state.problem)
        XCTAssertEqual(state.effect, .restartsApp)
    }

    func test_anotherWindowsLogLineDoesNotChangeTheAccount() async throws {
        try signIn(accountA, orgA, session: "AA", token: "token-a")
        try append(loadedLine(accountB, orgB), to: paths.log)
        let state = await seat().inspect()
        XCTAssertEqual(state.current, [keyA])
    }

    func test_deletedLogsLeaveTheAccountKnown() async throws {
        try signIn(accountA, orgA, session: "AA", token: "token-a", configOrg: .some(nil))
        try await seat().capture()
        try FileManager.default.removeItem(at: paths.log)
        var state = await seat().inspect()
        XCTAssertEqual(state.current, [keyA], "the copy holds the same session")

        // Another session of the account may be in another organization.
        try signIn(accountA, orgB, session: "BB", token: "token-b", configOrg: .some(nil), logs: false)
        state = await seat().inspect()
        XCTAssertTrue(state.current.isEmpty)
        XCTAssertNotNil(state.problem)
    }

    func test_settingsWithoutAnOrganizationFallBackToTheLog() async throws {
        try signIn(accountA, orgA, session: "AA", token: "token-a", configOrg: .some(nil))
        let state = await seat().inspect()
        XCTAssertEqual(state.current, [keyA])
    }

    func test_anOrganizationAnEarlierVersionLeftBehindIsNotBelieved() async throws {
        try signIn(accountA, orgA, session: "AA", token: "token-a")
        try await seat().capture()
        // An earlier version put A's cookies back without the organization next to them.
        try signIn(accountA, orgA, session: "AA", token: "token-a", configOrg: orgB)
        var state = await seat().inspect()
        XCTAssertEqual(state.current, [keyA])

        // With no copy of this session, the settings and the log contradict each other.
        try store.forget(.claudeApp, keyA)
        state = await seat().inspect()
        XCTAssertTrue(state.current.isEmpty)
        XCTAssertNotNil(state.problem)
    }

    func test_aCopyFiledUnderAnotherOrganizationIsCorrected() async throws {
        let wrong = SeatApp.claudeApp.key("\(accountA)/\(orgB)")
        try signIn(accountA, orgA, session: "AA", token: "token-a")
        let login = try ClaudeAppFiles.read(paths).inOrganization(of: "\(accountA)/\(orgB)")
        try store.save(.claudeApp, identity: "\(accountA)/\(orgB)", payload: login.payload(), now: Date())

        let state = await seat().inspect()
        XCTAssertEqual(state.current, [keyA], "the settings and the log agree")

        // While the app runs, the two can agree on the next organization before the cookies are written.
        try await seat().capture()
        XCTAssertEqual(Set(store.notes(.claudeApp).keys), [wrong])
        run(false)
        try await seat().capture()
        XCTAssertEqual(Set(store.notes(.claudeApp).keys), [keyA])
        let copy = try XCTUnwrap(store.load(.claudeApp, keyA))
        XCTAssertEqual(try JSONDecoder().decode(ClaudeAppLogin.self, from: copy.payload).organizationID, orgA)
    }

    func test_threeDifferentOrganizationsNameNobody() async throws {
        let orgC = "cccccccc-0000-4000-8000-0000000000fc"
        try signIn(accountA, orgA, session: "AA", token: "token-a")
        try await seat().capture()
        try signIn(accountA, orgC, session: "AA", token: "token-a", configOrg: orgB)
        let state = await seat().inspect()
        XCTAssertTrue(state.current.isEmpty)
        XCTAssertNotNil(state.problem)
    }

    func test_aMissingAppIsSignedOutWithoutAProblem() async throws {
        try FileManager.default.removeItem(at: paths.config)
        desktop = FakeApp(running: [], installed: false)
        let state = await seat().inspect()
        XCTAssertEqual(state, SeatState(app: .claudeApp, presence: .notInstalled, effect: .immediate))
    }

    func test_presenceCountsChatWithoutSessions() async throws {
        try signIn(accountA, orgA, session: "AA", token: "token-a")
        run(false)
        var state = await seat(entrypoints: ["cli"]).inspect()
        XCTAssertEqual(state.presence, .inUse, "signed in and run lately")
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-40 * 86_400)], ofItemAtPath: paths.log.path)
        state = await seat(entrypoints: ["cli"]).inspect()
        XCTAssertEqual(state.presence, .unused)
        state = await seat().inspect()
        XCTAssertEqual(state.presence, .inUse, "with no sessions at all, being signed in decides")
    }

    func test_aSignInIsSavedOnlyOnceItStaysTheSame() async throws {
        // The old account with the new organization, as the app has it for a moment while it loads.
        try signIn(accountA, orgB, session: "AA", token: "token-a", logs: false)
        let slow = ClaudeAppSeat(
            paths: paths, desktop: desktop, processes: processes,
            sessions: ClaudeCodeSessions(folder: home.url, processes: processes), activity: FakeActivity(), store: store,
            journal: home.journal, timing: AppTiming(settle: .milliseconds(400)), now: { Date() })
        async let saving: Void = slow.capture()
        try await Task.sleep(for: .milliseconds(100))
        try signIn(accountB, orgB, session: "BB", token: "token-b")
        try await saving
        XCTAssertTrue(store.notes(.claudeApp).isEmpty)

        try await seat().capture()
        XCTAssertEqual(Set(store.notes(.claudeApp).keys), [keyB])
    }

    /// B's cookies next to A's settings, as a change that stopped between the two leaves them.
    func test_aSignInWithAnotherAccountsSessionIsNeverSaved() async throws {
        try await signInBoth()
        try await seat().capture()
        let before = store.load(.claudeApp, keyA)
        try signIn(accountA, orgA, session: "BB", token: "token-a")

        await assertRefused(try await seat().capture(), "a different account")
        XCTAssertEqual(store.load(.claudeApp, keyA), before)

        await assertRefused(try await seat().change(to: keyB, ending: .upTo(0)), "a different account")
        XCTAssertEqual(store.load(.claudeApp, keyA), before)
        XCTAssertEqual(token, "token-a")
    }

    // MARK: Changing

    func test_changeReplacesTheSignInAndKeepsRenewedTokens() async throws {
        try await signInBoth()
        try await seat().capture()
        // The app renews B's tokens after CrossBar last saw them.
        try signIn(accountB, orgB, session: "BC", token: "token-b2")

        let state = try await seat().change(to: keyA, ending: .upTo(0))

        XCTAssertEqual(state.current, [keyA])
        XCTAssertEqual(config["lastKnownAccountUuid"] as? String, accountA)
        XCTAssertEqual(config["lastActiveOrgUuid"] as? String, orgA)
        XCTAssertEqual(token, "token-a")
        XCTAssertEqual(config["theme"] as? String, "dark")
        XCTAssertEqual(try cookies(), [".claude.ai:sessionKey:AA", ".example.com:other:01", "claude.ai:lastActiveOrg:AA00"])
        XCTAssertEqual(desktop.quits.count, 1)
        XCTAssertEqual(desktop.opened.count, 1)

        processes.set([.fake(601, claudePath)])
        _ = try await seat().change(to: keyB, ending: .upTo(0))
        XCTAssertEqual(token, "token-b2")
        XCTAssertEqual(try cookies(), [".claude.ai:sessionKey:BC", ".example.com:other:01", "claude.ai:lastActiveOrg:BC00"])
    }

    func test_anOrganizationOfTheSameAccountIsAnAccountOfItsOwn() async throws {
        try signIn(accountA, orgA, session: "AA", token: "token-a", orgCookie: "0A")
        try await seat().capture()
        try signIn(accountA, orgB, session: "AA", token: "token-a", orgCookie: "0B")
        run(false)
        let other = SeatApp.claudeApp.key("\(accountA)/\(orgB)")
        let state = await seat().inspect()
        XCTAssertEqual(state.current, [other])

        _ = try await seat().change(to: keyA, ending: .none)

        XCTAssertEqual(config["lastActiveOrgUuid"] as? String, orgA)
        XCTAssertTrue(try cookies().contains("claude.ai:lastActiveOrg:0A"))
        XCTAssertEqual(Set(store.notes(.claudeApp).keys), [keyA, other])
    }

    func test_anOldCopyTakesItsOrganizationFromItsIdentity() async throws {
        try await signInBoth()
        run(false)
        var copy = try XCTUnwrap(store.load(.claudeApp, keyA))
        var login = try JSONDecoder().decode(ClaudeAppLogin.self, from: copy.payload)
        login.config["lastActiveOrgUuid"] = nil
        copy.payload = try login.payload()
        try store.write(copy, .claudeApp, marks: SavedMarks())

        _ = try await seat().change(to: keyA, ending: .none)

        XCTAssertEqual(config["lastActiveOrgUuid"] as? String, orgA)
    }

    func test_aClosedAppIsChangedWithoutOpeningIt() async throws {
        try await signInBoth()
        run(false)
        let plan = await seat().plan(keyA)
        XCTAssertEqual(plan.effect, .immediate)

        _ = try await seat().change(to: keyA, ending: .none)

        XCTAssertEqual(config["lastKnownAccountUuid"] as? String, accountA)
        XCTAssertTrue(desktop.opened.isEmpty)
    }

    func test_anAppThatLoadsAnotherAccountGetsThePreviousSignInBack() async throws {
        try await signInBoth()
        run(true, loads: accountB)

        let error = await assertRefused(try await seat().change(to: keyA, ending: .upTo(0)), "is for a different account")

        XCTAssertEqual(error?.leftChanged, false)
        XCTAssertEqual(token, "token-b")
        XCTAssertEqual(config["lastActiveOrgUuid"] as? String, orgB)
        XCTAssertTrue(try cookies().contains(".claude.ai:sessionKey:BB"))
        XCTAssertEqual(desktop.quits.count, 2)
        XCTAssertEqual(desktop.opened.count, 2)
        XCTAssertNotNil(store.load(.claudeApp, keyA))
    }

    func test_anEndedSessionForgetsTheCopyAndPutsThePreviousSignInBack() async throws {
        try await signInBoth()
        run(true, refusesSession: true)

        await assertRefused(try await seat().change(to: keyA, ending: .upTo(0)), "You've been signed out of this account. Sign in again.")

        XCTAssertNil(store.load(.claudeApp, keyA))
        XCTAssertEqual(token, "token-b")
    }

    func test_anAppThatCannotBeClosedAgainLeavesAProblem() async throws {
        try await signInBoth()
        run(true, loads: accountB)
        let desktop = desktop!
        let paths = paths
        desktop.onOpen {
            desktop.stayOpen()
            try? append(loadedLine(accountB, orgB), to: paths.log)
        }

        let error = await assertRefused(try await seat().change(to: keyA, ending: .upTo(0)),
                                        SeatError.unfinished("quit Claude Desktop").message)
        XCTAssertEqual(error?.cause, "The saved sign-in is for a different account. Sign in again.")
        XCTAssertEqual(error?.leftChanged, true)
    }

    func test_aCopyThatClosedForTheUndoStaysClosed() async throws {
        try await signInBoth()
        run(true, loads: accountB)
        let desktop = desktop!
        let paths = paths
        desktop.onOpen {
            desktop.openStubbornCopy()
            try? append(loadedLine(accountB, orgB), to: paths.log)
        }

        await assertRefused(try await seat().change(to: keyA, ending: .upTo(0)), SeatError.unfinished("quit Claude Desktop").message)
        let running = await desktop.instances()
        XCTAssertEqual(running.map(\.pid), [999], "it would load a sign-in that hasn't been put back")
    }

    func test_undoWithANewSessionAsksToQuitDesktop() async throws {
        try await signInBoth()
        let (paths, processes) = (paths, processes!)
        let session = home.url.appendingPathComponent(".claude/sessions/10.json")
        desktop.onOpen {
            try? append(loadedLine(accountB, orgB), to: paths.log)
            try? write(json(["pid": 10, "entrypoint": "claude-desktop"]), to: session)
            processes.set([.fake(601, claudePath), .fake(10, "/x/claude", parent: 601)])
        }
        let error = await assertRefused(try await home.controller(seat()).change(.claudeApp, to: keyA, ending: .upTo(0)))
        XCTAssertEqual(error?.message, SeatError.unfinished("quit Claude Desktop").message)
        XCTAssertEqual(error?.cause, "The saved sign-in is for a different account. Sign in again.")
        XCTAssertEqual(error?.leftChanged, true)
        XCTAssertEqual(try home.journal.entry(.claudeApp)?.phase, .notPutBack)
        XCTAssertEqual(desktop.quits, [500])
    }

    func test_aFailedWritePutsTheCookiesBack() async throws {
        try await signInBoth()
        run(false)
        // Only the settings file refuses, after the cookies have been replaced.
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: paths.config.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: paths.config.path) }

        let error = await assertRefused(try await seat().change(to: keyA, ending: .none), "couldn't be replaced")

        XCTAssertEqual(error?.leftChanged, false)
        XCTAssertEqual(token, "token-b")
        XCTAssertTrue(try cookies().contains(".claude.ai:sessionKey:BB"))
    }

    func test_aSignInThatCannotBeKeptIsNeverReplaced() async throws {
        try await signInBoth()
        await assertRefused(
            try await seat(store: RefusingFiles(wrapped: store)).change(to: keyA, ending: .upTo(0)), "couldn't be saved")
        XCTAssertEqual(token, "token-b")
        XCTAssertEqual(desktop.opened.count, 1, "the app is opened again as it was")

        // Tokens gone, session cookie still there.
        run(true)
        var edited = config
        edited["oauth:tokenCacheV2"] = nil
        try write(json(edited), to: paths.config)
        await assertRefused(try await seat().change(to: keyA, ending: .upTo(0)), "isn't fully signed in")
        XCTAssertTrue(try cookies().contains(".claude.ai:sessionKey:BB"))
        XCTAssertTrue(desktop.quits.isEmpty)
    }

    func test_aSecondWindowRefusesThePlanAndTheChange() async throws {
        try await signInBoth()
        desktop = FakeApp(running: [AppInstance(pid: 500, bundle: nil), AppInstance(pid: 501, bundle: nil)])
        processes.set([
            .fake(500, claudePath),
            .fake(501, claudePath, ["--user-data-dir=\(home.url.path)/Library/Application Support/CrossBar/ClaudeWindows/x"])
        ])

        let plan = await seat().plan(keyA)
        XCTAssertEqual(plan.refusal, "Another copy of Claude is open. Quit it, then try again.")
        await assertRefused(try await seat().change(to: keyA, ending: .upTo(0)), "Another copy of Claude is open")
        await assertRefused(try await seat().beginSignIn(keyA, ending: .upTo(0)), "Another copy of Claude is open")
        XCTAssertTrue(desktop.quits.isEmpty)

        // The default folder, spelled out, is the app's own window.
        desktop = FakeApp(running: [AppInstance(pid: 500, bundle: nil)])
        processes.set([.fake(500, claudePath, ["--user-data-dir", paths.folder.path])])
        let own = await seat().plan(keyA)
        XCTAssertNil(own.refusal)
    }

    func test_thePlanCountsTheSessionsAChangeEnds() async throws {
        try await signInBoth()
        for pid in [10, 11] {
            try write(
                json(["pid": pid, "entrypoint": "claude-desktop"]),
                to: home.url.appendingPathComponent(".claude/sessions/\(pid).json"))
        }
        processes.set([.fake(500, claudePath), .fake(10, "/x/claude", parent: 500), .fake(11, "/x/claude", parent: 500)])

        let plan = await seat().plan(keyA)

        XCTAssertEqual(plan.runningSessions, 2)
        XCTAssertEqual(plan.effect, .restartsApp)
        XCTAssertTrue(plan.canChange)

        // Signing in again to the account in use quits the app too.
        let current = await seat().plan(keyB)
        XCTAssertTrue(current.isCurrent)
        XCTAssertEqual(current.runningSessions, 2)
    }

    // MARK: A change that was cut short

    /// Both accounts have copies and B is signed in, as CrossBar has it right before it writes A.
    private func beginChangeToA() async throws {
        try await signInBoth()
        try await seat().capture()
        run(false)
        try home.journal.begin(.claudeApp, from: keyB, to: keyA, now: Date())
    }

    private func copies() -> [SavedSignIn?] { [store.load(.claudeApp, keyA), store.load(.claudeApp, keyB)] }

    func test_aStopBetweenTheCookiesAndTheSettingsIsUndoneBeforeAnythingIsSaved() async throws {
        try await beginChangeToA()
        try signIn(accountB, orgB, session: "AA", token: "token-b", logs: false)
        let before = copies()

        let problems = await home.controller(seat()).capture()

        XCTAssertTrue(problems.isEmpty, "\(problems)")

        XCTAssertEqual(try cookies(), [".claude.ai:sessionKey:BB", ".example.com:other:01", "claude.ai:lastActiveOrg:BB00"])
        XCTAssertEqual(token, "token-b")
        XCTAssertEqual(copies(), before)
        XCTAssertNil(try home.journal.entry(.claudeApp))
        XCTAssertTrue(desktop.opened.isEmpty)
    }

    func test_aStopWhileTheAppIsSignedOutIsUndone() async throws {
        try await beginChangeToA()
        try home.journal.begin(.claudeApp, from: keyB, to: nil, now: Date())
        try execute("DELETE FROM cookies WHERE host_key IN ('claude.ai', '.claude.ai')")

        let problems = await home.controller(seat()).recover()

        XCTAssertTrue(problems.isEmpty, "\(problems)")
        XCTAssertTrue(try cookies().contains(".claude.ai:sessionKey:BB"))
        XCTAssertEqual(token, "token-b")
    }

    func test_aStopAfterBothWereWrittenFinishesTheChange() async throws {
        try await beginChangeToA()
        try signIn(accountA, orgA, session: "AA", token: "token-a", logs: false)

        let controller = home.controller(seat())
        let problems = await controller.recover()

        XCTAssertTrue(problems.isEmpty, "\(problems)")
        XCTAssertEqual(token, "token-a")
        XCTAssertNil(try home.journal.entry(.claudeApp))
    }

    func test_tokensTheAppRenewedSinceAreKept() async throws {
        try await beginChangeToA()
        for phase in [UnfinishedChange.Phase.changing, .notPutBack] {
            try home.journal.begin(.claudeApp, from: keyB, to: keyA, now: Date())
            if phase == .notPutBack { try home.journal.markNotPutBack(.claudeApp, target: keyA, now: Date()) }
            // The app opened with A, renewed its tokens and was closed again.
            try signIn(accountA, orgA, session: "AA", token: "renewed", logs: false)

            let problems = await home.controller(seat()).recover()

            XCTAssertTrue(problems.isEmpty, "\(problems)")
            XCTAssertEqual(token, "renewed")
        }
    }

    func test_aStopBetweenTwoOrganizationsOfOneAccountIsUndone() async throws {
        let other = SeatApp.claudeApp.key("\(accountA)/\(orgB)")
        try signIn(accountA, orgB, session: "AA", token: "token-2", orgCookie: "0B")
        try await seat().capture()
        try signIn(accountA, orgA, session: "AA", token: "token-1", orgCookie: "0A")
        try await seat().capture()
        run(false)
        try home.journal.begin(.claudeApp, from: keyA, to: other, now: Date())
        try signIn(accountA, orgA, session: "AA", token: "token-1", orgCookie: "0B", logs: false)

        let problems = await home.controller(seat()).capture()

        XCTAssertTrue(problems.isEmpty, "\(problems)")
        XCTAssertTrue(try cookies().contains("claude.ai:lastActiveOrg:0A"))
        XCTAssertEqual(config["lastActiveOrgUuid"] as? String, orgA)
        XCTAssertEqual(Set(store.notes(.claudeApp).keys), [keyA, other])
    }

    func test_aRunningAppIsNeitherQuitNorWrittenTo() async throws {
        try await beginChangeToA()
        try signIn(accountB, orgB, session: "AA", token: "token-b", logs: false)
        let before = copies()
        run(true)

        let controller = home.controller(seat())
        await controller.recover()
        let failed = await controller.capture()

        XCTAssertTrue(failed[.claudeApp]?.contains("quit") == true, "\(failed)")
        let state = await controller.state(of: .claudeApp)
        XCTAssertEqual(state?.problem, failed[.claudeApp])
        XCTAssertTrue(desktop.quits.isEmpty)
        XCTAssertTrue(desktop.opened.isEmpty)
        XCTAssertTrue(try cookies().contains(".claude.ai:sessionKey:AA"))
        XCTAssertEqual(copies(), before)
        XCTAssertNotNil(try home.journal.entry(.claudeApp))

        // The user quits it.
        run(false)
        let later = await home.controller(seat()).capture()
        XCTAssertTrue(later.isEmpty, "\(later)")
        XCTAssertTrue(try cookies().contains(".claude.ai:sessionKey:BB"))
        XCTAssertEqual(copies(), before)
    }

    func test_anAccountTheAppHasLoadedSinceIsNotInDoubt() async throws {
        try await beginChangeToA()
        run(true)
        // The change went through, or the user signed in again: a session CrossBar hasn't seen.
        try signIn(accountA, orgA, session: "AC", token: "token-a2", logs: false)
        var problems = await home.controller(seat()).recover()
        XCTAssertNotNil(problems[.claudeApp])

        try append("\(logTime(Date().addingTimeInterval(-3600))) [info] " + loadedLine(accountA, orgA), to: paths.log)
        problems = await home.controller(seat()).recover()
        XCTAssertNotNil(problems[.claudeApp], "that line is from before the change")

        try append("\(logTime(Date().addingTimeInterval(5))) [info] " + loadedLine(accountA, orgA), to: paths.log)
        problems = await home.controller(seat()).capture()
        XCTAssertTrue(problems.isEmpty, "\(problems)")
        let copy = try XCTUnwrap(store.load(.claudeApp, keyA))
        XCTAssertEqual(try JSONDecoder().decode(ClaudeAppLogin.self, from: copy.payload).config["oauth:tokenCacheV2"], "token-a2")
    }

    func test_aSignInWithNoCopyIsNotReplacedToUndoAChange() async throws {
        try await beginChangeToA()
        // A session of neither copy next to B's settings.
        try signIn(accountB, orgB, session: "CC", token: "token-b", logs: false)
        let before = copies()

        let problems = await home.controller(seat()).capture()

        XCTAssertEqual(problems[.claudeApp], "The last account change didn't finish. Sign in to Claude Desktop again.")
        XCTAssertTrue(try cookies().contains(".claude.ai:sessionKey:CC"))
        XCTAssertEqual(copies(), before)
    }

    func test_aChangeThatCouldNotBeUndoneIsUndoneOnceTheAppHasQuit() async throws {
        try await signInBoth()
        run(true)
        let (desktop, paths) = (desktop!, paths)
        desktop.onOpen {
            desktop.stayOpen()
            try? append(loadedLine(accountB, orgB), to: paths.log)
        }
        processes.set([.fake(500, claudePath)])
        await assertRefused(
            try await home.controller(seat()).change(.claudeApp, to: keyA, ending: .upTo(0)),
            SeatError.unfinished("quit Claude Desktop").message)
        XCTAssertEqual(try home.journal.entry(.claudeApp)?.phase, .notPutBack)
        XCTAssertEqual(try home.journal.entry(.claudeApp)?.previous, keyB)

        var problems = await home.controller(seat()).recover()
        XCTAssertEqual(problems[.claudeApp], "To finish the last account change, quit Claude Desktop.", "it is still open")
        run(false)
        problems = await home.controller(seat()).recover()

        XCTAssertTrue(problems.isEmpty, "\(problems)")
        XCTAssertEqual(token, "token-b")
        XCTAssertTrue(try cookies().contains(".claude.ai:sessionKey:BB"))
    }

    func test_nothingIsReplacedWithoutARecord() async throws {
        try await signInBoth()
        run(false)
        // A folder in the record's place.
        try FileManager.default.createDirectory(at: home.journal.url, withIntermediateDirectories: true)

        await assertRefused(try await seat().change(to: keyA, ending: .none), "record of account changes")

        XCTAssertEqual(token, "token-b")
        XCTAssertTrue(try cookies().contains(".claude.ai:sessionKey:BB"))
    }

    // MARK: The log

    func test_logIdentityIsTheLastLoadAndFollowsRotation() throws {
        try append(loadedLine(accountA, orgA) + "noise\n" + loadedLine(accountB, orgB), to: paths.log)
        XCTAssertEqual(ClaudeLog.currentIdentity(log: paths.log)?.folderKey, identityB)

        let offset = ClaudeLog.size(of: paths.log)
        try Data(loadedLine(accountA, orgA).utf8).write(to: paths.log)
        XCTAssertEqual(ClaudeAppLog.identity(in: paths.log, after: offset), identityA)
    }

    func test_endedSessionsBelongToTheAccountLoadedBeforeTheLogout() {
        let text = "2026-12-14 21:21:10 [info] " + loadedLine(accountA, orgA)
            + logoutLine("2026-12-14 21:51:11", involuntary: false)
            + "2026-12-14 21:51:30 [info] " + loadedLine(accountB, orgB)
            + "2026-12-14 23:25:48 [info] Starting app {\n"
            + logoutLine("2026-12-14 23:25:49", involuntary: true)

        let ended = ClaudeAppLog.endedSessions(in: text)

        XCTAssertEqual(Array(ended.keys), [identityA])
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        XCTAssertEqual(ended[identityA], formatter.date(from: "2026-12-14 21:51:11"))
    }

    func test_endedSessionsFollowWhatIsWrittenToTheLog() throws {
        try append("2026-12-14 21:21:10 [info] " + loadedLine(accountA, orgA), to: paths.log)
        XCTAssertEqual(ClaudeAppLog.endedSessions(log: paths.log), [:])

        try append(logoutLine("2026-12-14 21:51:11", involuntary: false), to: paths.log)
        let ended = ClaudeAppLog.endedSessions(log: paths.log)
        XCTAssertEqual(Array(ended.keys), [identityA])
        XCTAssertEqual(ClaudeAppLog.endedSessions(log: paths.log), ended)

        try append("2026-12-14 22:00:00 [info] " + loadedLine(accountA, orgA), to: paths.log)
        XCTAssertEqual(ClaudeAppLog.endedSessions(log: paths.log), [:])
    }

    func test_aCopySavedBeforeItsAccountLoggedOutIsNotOffered() async throws {
        try await signInBoth()
        try await seat().capture()
        var state = await seat().inspect()
        XCTAssertEqual(state.ready, [keyA, keyB])
        // Log Out in the app ends A's session; the logout is logged after A loaded and after the copy.
        let later = logTime(Date().addingTimeInterval(120))
        try append(
            loadedLine(accountA, orgA) + logoutLine(later, involuntary: false) + loadedLine(accountB, orgB), to: paths.log)

        state = await seat().inspect()
        XCTAssertEqual(state.ready, [keyB], "it is not offered")
        XCTAssertNotNil(store.load(.claudeApp, keyA), "looking deletes nothing")
        await assertRefused(try await seat().change(to: keyA, ending: .upTo(0)), "You've been signed out of this account. Sign in again.")
        let plan = await seat().plan(keyA)
        XCTAssertEqual(plan.refusal, "You've been signed out of this account. Sign in again.")
        try await seat().capture()
        XCTAssertNotNil(store.load(.claudeApp, keyA), "the log alone deletes nothing")
        XCTAssertEqual(state.current, [keyB])
    }

    /// Every Claude window writes to one log, so a logout there can be another window's.
    func test_aLogoutInAnotherWindowDeletesNoCopy() async throws {
        try signIn(accountB, orgB, session: "BB", token: "token-b")
        try await seat().capture()
        try signIn(accountA, orgA, session: "AA", token: "token-a")
        try await seat().capture()
        // A second window signs in to B by itself and logs out there.
        let later = logTime(Date().addingTimeInterval(120))
        try append(
            "\(later) [info] Starting app {\n" + loadedLine(accountB, orgB) + logoutLine(later, involuntary: false), to: paths.log)

        try await seat().capture()

        let copy = try XCTUnwrap(store.load(.claudeApp, keyB))
        XCTAssertEqual(try JSONDecoder().decode(ClaudeAppLogin.self, from: copy.payload).config["oauth:tokenCacheV2"], "token-b")
        let state = await seat().inspect()
        XCTAssertEqual(state.current, [keyA])
    }

    /// The logout was another window's, or the account signed in again after it.
    func test_anAccountThatLoadsAgainAfterALogoutStaysOffered() async throws {
        try signIn(accountA, orgA, session: "AA", token: "token-a")
        try await seat().capture()
        let later = logTime(Date().addingTimeInterval(120))
        try append(logoutLine(later, involuntary: false) + loadedLine(accountA, orgA), to: paths.log)
        try signIn(accountB, orgB, session: "BB", token: "token-b", logs: false)
        try await seat().capture()
        try signIn(accountA, orgA, session: "AA", token: "token-a", logs: false)

        var state = try await seat().change(to: keyB, ending: .upTo(0))
        XCTAssertEqual(state.ready, [keyA, keyB])
        processes.set([.fake(601, claudePath)])
        state = try await seat().change(to: keyA, ending: .upTo(0))
        XCTAssertEqual(state.current, [keyA])
    }

    // MARK: Signing in

    func test_openingTheSignInScreenKeepsTheOldAccountReady() async throws {
        try signIn(accountA, orgA, session: "AA", token: "token-a")

        try await seat().beginSignIn(keyB, ending: .upTo(0))

        XCTAssertNil(config["lastKnownAccountUuid"])
        XCTAssertNil(config["lastActiveOrgUuid"], "the app would restore the old organization from it")
        XCTAssertNil(token)
        XCTAssertEqual(config["theme"] as? String, "dark")
        XCTAssertEqual(try cookies(), [".example.com:other:01"])
        XCTAssertEqual(desktop.quits.count, 1)
        XCTAssertEqual(desktop.opened.count, 1)
        let state = await seat().inspect()
        XCTAssertTrue(state.current.isEmpty)
        XCTAssertEqual(state.ready, [keyA])

        try signIn(accountB, orgB, session: "BB", token: "token-b")
        processes.set([.fake(601, claudePath)])
        _ = try await seat().change(to: keyA, ending: .upTo(0))
        XCTAssertEqual(token, "token-a")
        XCTAssertNotNil(store.load(.claudeApp, keyB))
    }

    func test_openingTheSignInScreenRefusesASignInItCannotKeep() async throws {
        try signIn(accountA, orgA, session: "AA", token: "token-a")
        var edited = config
        edited["oauth:tokenCacheV2"] = nil
        try write(json(edited), to: paths.config)

        await assertRefused(try await seat().beginSignIn(keyB, ending: .upTo(0)), "isn't fully signed in")

        XCTAssertEqual(config["lastKnownAccountUuid"] as? String, accountA)
        XCTAssertTrue(try cookies().contains(".claude.ai:sessionKey:AA"))
        XCTAssertTrue(desktop.quits.isEmpty)
    }

    func test_openingTheSignInScreenOfASignedOutAppOnlyOpensIt() async throws {
        run(false)
        try await seat().beginSignIn(keyA, ending: .none)
        XCTAssertTrue(desktop.quits.isEmpty)
        XCTAssertEqual(desktop.opened.count, 1)
    }
}

/// The Claude app's copies on a disk that is full.
private struct RefusingFiles: SavedSignInStore {
    let wrapped: FileSignInStore
    func notes(_ app: SeatApp) throws -> [AccountKey: SavedNote] { wrapped.notes(app) }
    func load(_ app: SeatApp, _ key: AccountKey) throws -> SavedSignIn? { wrapped.load(app, key) }
    func write(_ copy: SavedSignIn, _ app: SeatApp, marks: SavedMarks) throws { throw SeatError("The disk is full.") }
    func forget(_ app: SeatApp, _ key: AccountKey) throws {}
}

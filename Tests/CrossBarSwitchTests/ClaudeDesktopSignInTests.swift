import Foundation
import os
import SQLite3
import XCTest
@testable import CrossBarSwitch

private let accountA = "aaaaaaaa-0000-4000-8000-00000000000a"
private let orgA = "aaaaaaaa-0000-4000-8000-0000000000fa"
private let accountB = "bbbbbbbb-0000-4000-8000-00000000000b"
private let orgB = "bbbbbbbb-0000-4000-8000-0000000000fb"
private let identityA = "\(accountA)/\(orgA)"
private let identityB = "\(accountB)/\(orgB)"

private func loadedLine(_ account: String, _ org: String) -> String {
    "[info] [LocalSessionManager] Initialization succeeded — accountId=\(account), orgId=\(org)\n"
}

private func logoutLine(_ time: String, involuntary: Bool) -> String {
    "\(time) [info] [signin] window 1 at the logout page (involuntary=1: \(involuntary ? "yes" : "no"); allSessions: no)\n"
}

/// The Claude app: on open it logs the account its settings file names, as the real app does once the
/// account has loaded. `loads` overrides that, for an app that comes back as another account.
final class FakeClaudeApp: ManagedApp {
    private let state = OSAllocatedUnfairLock(
        initialState: (running: false, opened: 0, quits: 0, loads: String?.none, refused: false))
    let paths: ClaudeDesktopPaths
    let orgs: [String: String]

    init(paths: ClaudeDesktopPaths, orgs: [String: String], running: Bool) {
        self.paths = paths
        self.orgs = orgs
        state.withLock { $0.running = running }
    }

    func isRunning() async -> Bool { state.withLock { $0.running } }
    func requestQuit() async { state.withLock { $0.running = false; $0.quits += 1 } }

    func open() async throws {
        let (override, refused) = state.withLock { s -> (String?, Bool) in
            s.running = true; s.opened += 1; return (s.loads, s.refused)
        }
        if refused {
            try appendLog("2026-12-14 23:25:48 [info] Starting app {\n" + logoutLine("2026-12-14 23:25:49", involuntary: true))
            return
        }
        let config = try JSONSerialization.jsonObject(with: Data(contentsOf: paths.config)) as! [String: Any]
        // Signed out: the app shows its sign-in screen and loads no account.
        guard let account = override ?? (config["lastKnownAccountUuid"] as? String) else { return }
        try appendLog(loadedLine(account, orgs[account]!))
    }

    func appendLog(_ line: String) throws {
        let handle = try FileHandle(forWritingTo: paths.log)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line.utf8))
    }

    func loadInstead(_ account: String) { state.withLock { $0.loads = account } }
    /// The server no longer accepts the session the app opens with, so it lands on the logout page.
    func refuseSession() { state.withLock { $0.refused = true } }
    var opened: Int { state.withLock { $0.opened } }
    var quits: Int { state.withLock { $0.quits } }
}

final class ClaudeDesktopSignInTests: XCTestCase {
    private var home: TestHome!
    private var keychain: MemoryKeychain!
    private var app: FakeClaudeApp!
    private var switcher: SignInSwitcher!

    private var paths: ClaudeDesktopPaths { .standard(home: home.url) }
    private var claudeConfigURL: URL { home.url.appendingPathComponent(".claude.json") }

    override func setUpWithError() throws {
        home = TestHome()
        keychain = MemoryKeychain()
        try FileManager.default.createDirectory(at: paths.config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"theme":"dark"}"#.utf8).write(to: paths.config)
        try Data().write(to: paths.log)
        try createCookieDatabase()
        makeSwitcher(running: true)
    }

    override func tearDown() { home.tearDown() }

    private func makeSwitcher(running: Bool) {
        app = FakeClaudeApp(paths: paths, orgs: [accountA: orgA, accountB: orgB], running: running)
        switcher = SignInSwitcher(
            claude: ClaudeCodeSignIn(
                paths: ClaudeCodePaths(service: "test", account: "test", config: claudeConfigURL), keychain: keychain),
            desktop: ClaudeDesktopSignIn(
                paths: paths, app: app, quitTimeout: .seconds(1), confirmTimeout: .milliseconds(300), poll: .milliseconds(10)),
            codex: CodexSignIn(
                paths: CodexPaths(home: home.url.appendingPathComponent(".codex")), desktop: FakeDesktop(running: false),
                cliCount: { 0 }),
            root: home.url.appendingPathComponent("SignIns"))
    }

    // MARK: Fixtures

    private func createCookieDatabase() throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(paths.cookies.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
            CREATE TABLE meta (key TEXT NOT NULL UNIQUE PRIMARY KEY, value TEXT);
            INSERT INTO meta VALUES ('version', '24');
            CREATE TABLE cookies (host_key TEXT NOT NULL, name TEXT NOT NULL, path TEXT NOT NULL,
                encrypted_value BLOB NOT NULL, expires_utc INTEGER NOT NULL);
            INSERT INTO cookies VALUES ('.example.com', 'other', '/', x'01', 13400000000000000);
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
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

    /// Signs the Claude app in as `account` the way the app leaves its files once the account has loaded.
    private func signInDesktop(_ account: String, _ org: String, session: String, token: String) throws {
        var config = try JSONSerialization.jsonObject(with: Data(contentsOf: paths.config)) as! [String: Any]
        config["lastKnownAccountUuid"] = account
        config["oauth:tokenCacheV2"] = token
        try JSONSerialization.data(withJSONObject: config).write(to: paths.config)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(paths.cookies.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
            DELETE FROM cookies WHERE host_key IN ('claude.ai', '.claude.ai');
            INSERT INTO cookies VALUES ('.claude.ai', 'sessionKey', '/', x'\(session)', 13400000000000000);
            INSERT INTO cookies VALUES ('claude.ai', 'lastActiveOrg', '/', x'\(session)00', 13400000000000000);
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        try app.appendLog(loadedLine(account, org))
    }

    private func signInClaudeCode(_ account: String, _ org: String, refresh: String) throws {
        keychain.set(["claudeAiOauth": [
            "accessToken": "access-\(refresh)", "refreshToken": refresh, "expiresAt": 1_900_000_000_000,
            "accountUuid": account, "organizationUuid": org
        ]])
        let config: [String: Any] = ["oauthAccount": ["accountUuid": account, "organizationUuid": org]]
        try JSONSerialization.data(withJSONObject: config).write(to: claudeConfigURL)
    }

    private var desktopConfig: [String: Any] {
        get throws { try JSONSerialization.jsonObject(with: Data(contentsOf: paths.config)) as! [String: Any] }
    }

    private var claudeCodeAccount: String? {
        (keychain.object["claudeAiOauth"] as? [String: Any])?["accountUuid"] as? String
    }

    // MARK: Tests

    func test_statusNamesTheAccountTheLogLoadedAndSavesIt() throws {
        try signInDesktop(accountA, orgA, session: "AA", token: "token-a")

        let status = switcher.status(.claudeDesktop)

        XCTAssertEqual(status.current, identityA)
        XCTAssertEqual(status.saved, [identityA])
        XCTAssertNil(status.problem)
    }

    func test_deletedLogsLeaveTheSavedSessionRecognizable() throws {
        try signInDesktop(accountA, orgA, session: "AA", token: "token-a")
        _ = switcher.status(.claudeDesktop)
        try FileManager.default.removeItem(at: paths.log)

        XCTAssertEqual(switcher.status(.claudeDesktop), SignInStatus(current: identityA, saved: [identityA]))
    }

    func test_deletedLogsLeaveANewSessionUnnamed() throws {
        try signInDesktop(accountA, orgA, session: "AA", token: "token-a")
        _ = switcher.status(.claudeDesktop)
        // Another session of the account may be in another organization.
        try signInDesktop(accountA, orgB, session: "BB", token: "token-b")
        try FileManager.default.removeItem(at: paths.log)

        let status = switcher.status(.claudeDesktop)

        XCTAssertNil(status.current)
        XCTAssertNotNil(status.problem)
    }

    func test_statusWithoutTheAppIsSignedOutWithoutAProblem() throws {
        try FileManager.default.removeItem(at: paths.config)

        let status = switcher.status(.claudeDesktop)

        XCTAssertEqual(status, SignInStatus(current: nil, saved: []))
    }

    func test_statusWhileTheAppIsStillLoadingANewAccountNamesNoOne() throws {
        try signInDesktop(accountA, orgA, session: "AA", token: "token-a")
        var config = try desktopConfig
        config["lastKnownAccountUuid"] = accountB
        try JSONSerialization.data(withJSONObject: config).write(to: paths.config)

        let status = switcher.status(.claudeDesktop)

        XCTAssertNil(status.current)
        XCTAssertNotNil(status.problem)
    }

    func test_switchMovesClaudeCodeAndTheClaudeAppAndKeepsRenewedTokens() async throws {
        try signInClaudeCode(accountA, orgA, refresh: "a1")
        try signInDesktop(accountA, orgA, session: "AA", token: "token-a")
        _ = switcher.status(.claude)
        _ = switcher.status(.claudeDesktop)
        try signInClaudeCode(accountB, orgB, refresh: "b1")
        try signInDesktop(accountB, orgB, session: "BB", token: "token-b")
        _ = switcher.status(.claudeDesktop)
        // The app renews B's tokens after CrossBar last saw them.
        try signInDesktop(accountB, orgB, session: "BC", token: "token-b2")

        let outcome = try await switcher.switchAccount(.claude, identity: identityA)

        XCTAssertEqual(outcome, .switched)
        XCTAssertEqual(claudeCodeAccount, accountA)
        XCTAssertEqual(try desktopConfig["lastKnownAccountUuid"] as? String, accountA)
        XCTAssertEqual(try desktopConfig["oauth:tokenCacheV2"] as? String, "token-a")
        XCTAssertEqual(try desktopConfig["theme"] as? String, "dark")
        XCTAssertEqual(try cookies(), [".claude.ai:sessionKey:AA", ".example.com:other:01", "claude.ai:lastActiveOrg:AA00"])
        XCTAssertEqual(app.quits, 1)
        XCTAssertEqual(app.opened, 1)

        _ = try await switcher.switchAccount(.claude, identity: identityB)
        XCTAssertEqual(try desktopConfig["oauth:tokenCacheV2"] as? String, "token-b2")
        XCTAssertEqual(try cookies(), [".claude.ai:sessionKey:BC", ".example.com:other:01", "claude.ai:lastActiveOrg:BC00"])
    }

    func test_anAppWithNothingSavedForTheAccountKeepsItsSignIn() async throws {
        try signInClaudeCode(accountA, orgA, refresh: "a1")
        _ = switcher.status(.claude)
        try signInClaudeCode(accountB, orgB, refresh: "b1")
        try signInDesktop(accountB, orgB, session: "BB", token: "token-b")

        let outcome = try await switcher.switchAccount(.claude, identity: identityA)

        XCTAssertEqual(outcome, .switched)
        XCTAssertEqual(claudeCodeAccount, accountA)
        XCTAssertEqual(try desktopConfig["lastKnownAccountUuid"] as? String, accountB)
        XCTAssertEqual(app.quits, 0)
    }

    func test_aClosedAppIsSwitchedWithoutOpeningIt() async throws {
        try signInDesktop(accountA, orgA, session: "AA", token: "token-a")
        _ = switcher.status(.claudeDesktop)
        try signInDesktop(accountB, orgB, session: "BB", token: "token-b")
        makeSwitcher(running: false)

        _ = try await switcher.switchAccount(.claude, identity: identityA)

        XCTAssertEqual(try desktopConfig["lastKnownAccountUuid"] as? String, accountA)
        XCTAssertEqual(app.opened, 0)
    }

    func test_anAppThatLoadsAnotherAccountFailsAndNamesWhatDidSwitch() async throws {
        try signInClaudeCode(accountA, orgA, refresh: "a1")
        try signInDesktop(accountA, orgA, session: "AA", token: "token-a")
        _ = switcher.status(.claude)
        _ = switcher.status(.claudeDesktop)
        try signInClaudeCode(accountB, orgB, refresh: "b1")
        try signInDesktop(accountB, orgB, session: "BB", token: "token-b")
        app.loadInstead(accountB)

        do {
            _ = try await switcher.switchAccount(.claude, identity: identityA)
            XCTFail("expected an error")
        } catch let error as SwitchError {
            XCTAssertTrue(error.message.hasPrefix("Claude Code switched to this account, but the Claude app did not."), error.message)
        }
        XCTAssertEqual(claudeCodeAccount, accountA)
    }

    func test_logIdentityIsTheLastLoadAndFollowsRotation() throws {
        try app.appendLog(loadedLine(accountA, orgA) + "noise\n" + loadedLine(accountB, orgB))
        XCTAssertEqual(ClaudeDesktopLog.currentIdentity(log: paths.log), identityB)

        let offset = ClaudeDesktopLog.size(of: paths.log)
        try Data(loadedLine(accountA, orgA).utf8).write(to: paths.log)
        XCTAssertEqual(ClaudeDesktopLog.identity(in: paths.log, after: offset), identityA)
    }

    func test_endedSessionsBelongToTheAccountLoadedBeforeTheLogout() {
        let text = "2026-12-14 21:21:10 [info] " + loadedLine(accountA, orgA)
            + logoutLine("2026-12-14 21:51:11", involuntary: false)
            + "2026-12-14 21:51:30 [info] " + loadedLine(accountB, orgB)
            + "2026-12-14 23:25:48 [info] Starting app {\n"
            + logoutLine("2026-12-14 23:25:49", involuntary: true)

        let ended = ClaudeDesktopLog.endedSessions(in: text)

        XCTAssertEqual(Array(ended.keys), [identityA])
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        XCTAssertEqual(ended[identityA], formatter.date(from: "2026-12-14 21:51:11"))
    }

    func test_statusForgetsACopySavedBeforeItsAccountLoggedOut() throws {
        try signInDesktop(accountA, orgA, session: "AA", token: "token-a")
        _ = switcher.status(.claudeDesktop)
        try signInDesktop(accountB, orgB, session: "BB", token: "token-b")
        XCTAssertEqual(switcher.status(.claudeDesktop).saved, [identityA, identityB])
        // Log Out in the app ends A's session; the logout is logged after A loaded and after the copy.
        let later = Date().addingTimeInterval(120)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        try app.appendLog(loadedLine(accountA, orgA) + logoutLine(formatter.string(from: later), involuntary: false)
            + loadedLine(accountB, orgB))

        let status = switcher.status(.claudeDesktop)

        XCTAssertEqual(status.saved, [identityB])
        XCTAssertEqual(status.current, identityB)
    }

    func test_aSwitchThatOpensSignedOutForgetsTheCopy() async throws {
        try signInDesktop(accountA, orgA, session: "AA", token: "token-a")
        _ = switcher.status(.claudeDesktop)
        try signInDesktop(accountB, orgB, session: "BB", token: "token-b")
        app.refuseSession()

        do {
            _ = try await switcher.switchAccount(.claude, identity: identityA)
            XCTFail("expected an error")
        } catch let error as SwitchError {
            XCTAssertTrue(error.message.contains("session in the Claude app has ended"), error.message)
        }
        XCTAssertFalse(switcher.status(.claudeDesktop).saved.contains(identityA))
    }

    func test_openingTheSignInScreenKeepsTheOldAccountSwitchable() async throws {
        try signInDesktop(accountA, orgA, session: "AA", token: "token-a")

        try await switcher.openClaudeAppSignIn()

        XCTAssertNil(try desktopConfig["lastKnownAccountUuid"])
        XCTAssertNil(try desktopConfig["oauth:tokenCacheV2"])
        XCTAssertEqual(try desktopConfig["theme"] as? String, "dark")
        XCTAssertEqual(try cookies(), [".example.com:other:01"])
        XCTAssertEqual(app.quits, 1)
        XCTAssertEqual(app.opened, 1)
        XCTAssertEqual(switcher.status(.claudeDesktop), SignInStatus(current: nil, saved: [identityA]))

        try signInDesktop(accountB, orgB, session: "BB", token: "token-b")
        XCTAssertEqual(switcher.status(.claudeDesktop).saved, [identityA, identityB])
        _ = try await switcher.switchAccount(.claude, identity: identityA)
        XCTAssertEqual(try desktopConfig["oauth:tokenCacheV2"] as? String, "token-a")
    }

    func test_openingTheSignInScreenRefusesASignInItCannotKeep() async throws {
        try signInDesktop(accountA, orgA, session: "AA", token: "token-a")
        var config = try desktopConfig
        config["oauth:tokenCacheV2"] = nil
        try JSONSerialization.data(withJSONObject: config).write(to: paths.config)

        await XCTAssertThrowsAsync(try await switcher.openClaudeAppSignIn())

        XCTAssertEqual(try desktopConfig["lastKnownAccountUuid"] as? String, accountA)
        XCTAssertTrue(try cookies().contains(".claude.ai:sessionKey:AA"))
        XCTAssertEqual(app.opened, 1)
    }

    func test_openingTheSignInScreenOfASignedOutAppOnlyOpensIt() async throws {
        makeSwitcher(running: false)

        try await switcher.openClaudeAppSignIn()

        XCTAssertEqual(app.quits, 0)
        XCTAssertEqual(app.opened, 1)
    }

    func test_theAppNeedsASignInOnlyForAnAccountItNeverHad() throws {
        try signInDesktop(accountA, orgA, session: "AA", token: "token-a")
        XCTAssertFalse(switcher.claudeAppNeedsSignIn(to: identityA))
        XCTAssertTrue(switcher.claudeAppNeedsSignIn(to: identityB))

        try signInDesktop(accountB, orgB, session: "BB", token: "token-b")
        XCTAssertFalse(switcher.claudeAppNeedsSignIn(to: identityA), "a saved sign-in is enough")

        try FileManager.default.removeItem(at: paths.config)
        XCTAssertFalse(switcher.claudeAppNeedsSignIn(to: "someone/else"), "there is no Claude app to sign in")
    }
}

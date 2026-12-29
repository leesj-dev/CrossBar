import Foundation
import XCTest
@testable import CrossBarSeats

private func claudeOAuth(account: String, org: String, refresh: String) -> [String: Any] {
    ["accessToken": "access-\(refresh)", "refreshToken": refresh, "expiresAt": 1_900_000_000_000,
     "scopes": ["user:inference", "user:profile"], "accountUuid": account, "organizationUuid": org]
}

final class ClaudeCodeSeatTests: XCTestCase {
    private var home: TestHome!
    private var item: MemoryLoginItem!
    private var store: MemorySignInStore!
    private var processes: FakeProcesses!

    private let keyA = AccountKey(provider: "claude", identity: "acct-a/org-a")
    private let keyB = AccountKey(provider: "claude", identity: "acct-b/org-b")
    private var configURL: URL { home.url.appendingPathComponent(".claude.json") }
    private var sessionsURL: URL { home.url.appendingPathComponent(".claude/sessions") }
    private var config: [String: Any] { object(try? Data(contentsOf: configURL)) }
    private var oauth: [String: Any] { object(try? item.read())["claudeAiOauth"] as? [String: Any] ?? [:] }

    override func setUp() {
        home = TestHome()
        item = MemoryLoginItem()
        store = MemorySignInStore()
        processes = FakeProcesses()
    }

    override func tearDown() { home.tearDown() }

    private func seat(
        item: (any LoginItem)? = nil, store: (any SavedSignInStore)? = nil, entrypoints: Set<String> = []
    ) -> ClaudeCodeSeat {
        ClaudeCodeSeat(
            paths: ClaudeCodePaths(home: home.url, environment: [:], userName: "test"), item: item ?? self.item,
            sessions: ClaudeCodeSessions(folder: sessionsURL, processes: processes),
            activity: FakeActivity(entrypoints: entrypoints), store: store ?? self.store,
            journal: home.journal, now: { Date() })
    }

    private func signIn(_ account: String, _ org: String, refresh: String) throws {
        var entries = object(try item.read())
        entries["claudeAiOauth"] = claudeOAuth(account: account, org: org, refresh: refresh)
        try item.write(json(entries))
        var config = config
        config["oauthAccount"] = ["accountUuid": account, "organizationUuid": org, "emailAddress": "\(account)@example.com"]
        try write(json(config), to: configURL)
    }

    /// A has a copy and B is signed in.
    private func signInBoth() async throws {
        try signIn("acct-a", "org-a", refresh: "a1")
        try await seat().capture()
        try signIn("acct-b", "org-b", refresh: "b1")
    }

    private func startSession(_ pid: Int32, entrypoint: String?) throws {
        var session: [String: Any] = ["pid": Int(pid), "sessionId": "s"]
        session["entrypoint"] = entrypoint
        try write(json(session), to: sessionsURL.appendingPathComponent("\(pid).json"))
    }

    // MARK: State

    func test_missingAndUnreadableSessions() async throws {
        try await signInBoth()
        let missing = await seat().plan(keyA)
        XCTAssertTrue(missing.canChange)
        try write(Data(), to: sessionsURL)
        let unreadable = await seat().plan(keyA)
        XCTAssertNotNil(unreadable.refusal)
        await assertRefused(try await seat().change(to: keyA, ending: .none))
    }

    func test_aBrokenSessionsLinkIsNotAnAbsentFolder() async throws {
        try await signInBoth()
        try FileManager.default.createDirectory(at: sessionsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: sessionsURL, withDestinationURL: home.url.appendingPathComponent("missing"))
        await assertRefused(try await seat().change(to: keyA, ending: .none))
    }

    func test_configLinkAndModeAreKept() async throws {
        try await signInBoth()
        let target = home.url.appendingPathComponent("settings")
        try FileManager.default.moveItem(at: configURL, to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: target.path)
        try FileManager.default.createSymbolicLink(atPath: configURL.path, withDestinationPath: "settings")
        _ = try await seat().change(to: keyA, ending: .none)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: configURL.path), "settings")
        XCTAssertEqual(try Data(contentsOf: target), try Data(contentsOf: configURL))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int, 0o640)
    }

    func test_concurrentConfigChangeIsKept() async throws {
        try await signInBoth()
        let url = configURL
        let changed = json(["oauthAccount": ["accountUuid": "other"], "theme": "light"])
        let watched = WatchedItem(wrapped: item) { try? changed.write(to: url) }
        let controller = home.controller(seat(item: watched))
        await assertRefused(try await controller.change(.claudeCode, to: keyA, ending: .none))
        XCTAssertEqual(try Data(contentsOf: url), changed)
        let failures = await controller.capture()
        XCTAssertNotNil(failures[.claudeCode])
        XCTAssertEqual(try Data(contentsOf: url), changed)
        let problems = await home.controller(seat()).recover()
        XCTAssertNotNil(problems[.claudeCode])
        XCTAssertNotNil(try home.journal.entry(.claudeCode))
        XCTAssertEqual(try Data(contentsOf: url), changed)
        XCTAssertEqual(oauth["refreshToken"] as? String, "b1")
    }

    func test_stateNamesTheAccountAndOffersIt() async throws {
        try signIn("acct-a", "org-a", refresh: "a1")

        let state = await seat().inspect()

        XCTAssertEqual(state.current, [keyA])
        XCTAssertEqual(state.ready, [keyA], "the account in use needs no sign-in, even before it is saved")
        XCTAssertNil(state.problem)
        XCTAssertEqual(state.effect, .immediate)
        XCTAssertTrue(store.notes(.claudeCode).isEmpty, "looking saves nothing")
    }

    func test_captureKeepsRenewedTokens() async throws {
        try signIn("acct-a", "org-a", refresh: "a1")
        try await seat().capture()
        try signIn("acct-a", "org-a", refresh: "a2")
        try await seat().capture()

        let copy = try XCTUnwrap(store.load(.claudeCode, keyA))
        XCTAssertEqual(ClaudeCodeLogin.parts(of: copy.payload)?.refreshToken, "a2")
    }

    func test_identityFallsBackToTheConfigAccount() {
        XCTAssertEqual(ClaudeCodeLogin(oauth: [:], account: ["accountUuid": "a", "organizationUuid": "o"]).identity, "a/o")
        XCTAssertEqual(ClaudeCodeLogin(oauth: ["accountUuid": "a"], account: ["organizationUuid": "o"]).identity, "a")
        XCTAssertNil(ClaudeCodeLogin(oauth: [:], account: nil).identity)
    }

    func test_pathsIgnoreClaudeConfigDir() {
        let home = URL(fileURLWithPath: "/Users/example")
        let plain = ClaudeCodePaths(home: home, environment: ["USER": "example", "CLAUDE_CONFIG_DIR": "/tmp/work"], userName: "x")
        XCTAssertEqual(plain.service, "Claude Code-credentials")
        XCTAssertEqual(plain.account, "example")
        XCTAssertEqual(plain.config.path, "/Users/example/.claude.json")
        XCTAssertEqual(ClaudeCodePaths(home: home, environment: ["USER": "a b"], userName: "x").account, "claude-code-user")
    }

    func test_presenceFollowsTheEntrypointsAndThenTheSignIn() async throws {
        var state = await seat().inspect()
        XCTAssertEqual(state.presence, .notInstalled)
        try signIn("acct-a", "org-a", refresh: "a1")
        state = await seat().inspect()
        XCTAssertEqual(state.presence, .inUse, "with no sessions at all, being signed in decides")
        state = await seat(entrypoints: ["claude-desktop"]).inspect()
        XCTAssertEqual(state.presence, .unused)
        state = await seat(entrypoints: ["claude-desktop", "claude-vscode"]).inspect()
        XCTAssertEqual(state.presence, .inUse)
        state = await seat(entrypoints: ["claude-desktop", "sdk-cli"]).inspect()
        XCTAssertEqual(state.presence, .unused, "scripts say nothing about use")
    }

    // MARK: Changing

    func test_changeReplacesOnlyTheSignInAndKeepsRenewedTokens() async throws {
        try item.write(json(["mcpOAuth": ["server": ["accessToken": "mcp"]]]))
        try await signInBoth()
        var edited = config
        edited["theme"] = "dark"
        try write(json(edited), to: configURL)
        // Claude Code renews B's tokens after CrossBar last saw them.
        try signIn("acct-b", "org-b", refresh: "b2")

        let state = try await seat().change(to: keyA, ending: .none)

        XCTAssertEqual(state.current, [keyA])
        XCTAssertEqual(oauth["refreshToken"] as? String, "a1")
        XCTAssertNotNil(object(try item.read())["mcpOAuth"], "MCP servers' tokens stay in the item")
        XCTAssertEqual((config["oauthAccount"] as? [String: Any])?["emailAddress"] as? String, "acct-a@example.com")
        XCTAssertEqual(config["theme"] as? String, "dark")

        _ = try await seat().change(to: keyB, ending: .none)
        XCTAssertEqual(oauth["refreshToken"] as? String, "b2")
    }

    func test_changeToTheAccountInUseWritesNothing() async throws {
        try signIn("acct-a", "org-a", refresh: "a1")
        let before = try item.read()

        let refusing = seat(item: FaultyItem(item, [.refuses]))
        let plan = await refusing.plan(keyA)
        XCTAssertTrue(plan.isCurrent)
        XCTAssertNil(plan.refusal)
        _ = try await refusing.change(to: keyA, ending: .none)

        XCTAssertEqual(try item.read(), before)
        XCTAssertNotNil(store.load(.claudeCode, keyA))
    }

    func test_anAccountWithNoCopyIsRefused() async throws {
        try signIn("acct-a", "org-a", refresh: "a1")
        let unknown = AccountKey(provider: "claude", identity: "acct-z/org-z")

        let plan = await seat().plan(unknown)
        XCTAssertEqual(plan.refusal, "You haven't signed in to this account.")
        await assertRefused(try await seat().change(to: unknown, ending: .none), "You haven't signed in to this account.")
        XCTAssertEqual(oauth["accountUuid"] as? String, "acct-a")
    }

    func test_aKeychainRefusalLeavesTheConfigAlone() async throws {
        try await signInBoth()

        let error = await assertRefused(
            try await seat(item: FaultyItem(item, [.refuses])).change(to: keyA, ending: .none), "Keychain")

        XCTAssertEqual(error?.leftChanged, false)
        XCTAssertEqual((config["oauthAccount"] as? [String: Any])?["accountUuid"] as? String, "acct-b")
        XCTAssertEqual(oauth["refreshToken"] as? String, "b1")
    }

    func test_aConfigThatCannotBeWrittenPutsTheKeychainBack() async throws {
        try await signInBoth()
        // The controller's lock file has made this folder by the time anything is replaced.
        try FileManager.default.createDirectory(at: home.lockFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        // A read-only home folder refuses the replacement file.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: home.url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.url.path) }

        let error = await assertRefused(try await seat().change(to: keyA, ending: .none), "couldn't be updated")

        XCTAssertEqual(error?.leftChanged, false)
        XCTAssertEqual(oauth["refreshToken"] as? String, "b1")
    }

    func test_aWriteThatDoesNotReadBackIsUndone() async throws {
        try await signInBoth()
        let before = try item.read()
        let other = json(["claudeAiOauth": claudeOAuth(account: "acct-x", org: "org-x", refresh: "x")])

        let error = await assertRefused(
            try await seat(item: FaultyItem(item, [.stores(other)])).change(to: keyA, ending: .none), "Claude Code's sign-in couldn't be updated.")

        XCTAssertEqual(error?.leftChanged, false)
        XCTAssertEqual(try item.read(), before)
        XCTAssertEqual((config["oauthAccount"] as? [String: Any])?["accountUuid"] as? String, "acct-b")
    }

    func test_aKeychainThatStopsAnsweringLeavesTheChangeInTheJournal() async throws {
        try await signInBoth()
        try write(try XCTUnwrap(item.read()), to: home.url.appendingPathComponent("item"))
        // Prints the item until the first write, and answers nothing from then on.
        let tool = home.url.appendingPathComponent("security")
        try write(Data("""
        #!/bin/sh
        here=$(dirname "$0")
        [ -f "$here/stuck" ] && exec sleep 5
        [ "$1" = "-i" ] && { : > "$here/stuck"; exec sleep 5; }
        cat "$here/item"
        """.utf8), to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        // Long enough for the reads before that, also on a busy Mac.
        let silent = SecurityCommandItem(
            app: .claudeCode, service: "test-service", account: "test", tool: tool.path, limit: .seconds(2))

        let error = await assertRefused(
            try await home.controller(seat(item: silent)).change(.claudeCode, to: keyA, ending: .none))

        XCTAssertEqual(error?.leftChanged, true)
        XCTAssertEqual(try home.journal.entry(.claudeCode)?.phase, .notPutBack)
    }

    func test_aFailedRestoreSaysSo() async throws {
        try await signInBoth()
        let other = json(["claudeAiOauth": claudeOAuth(account: "acct-x", org: "org-x", refresh: "x")])

        let error = await assertRefused(
            try await seat(item: FaultyItem(item, [.stores(other), .refuses])).change(to: keyA, ending: .none),
            "The previous sign-in couldn't be restored. Sign in to Claude CLI again.")

        XCTAssertEqual(error?.leftChanged, true)
        XCTAssertEqual(error?.cause, "Claude Code's sign-in couldn't be updated.", "the log still says what went wrong")
    }

    func test_tokensTheDaemonRenewsDuringTheWriteAreNotReplacedByOlderOnes() async throws {
        try await signInBoth()
        let renewed = json(["claudeAiOauth": claudeOAuth(account: "acct-b", org: "org-b", refresh: "b2")])

        let error = await assertRefused(try await seat(item: FaultyItem(item, [.stores(renewed)])).change(to: keyA, ending: .none))

        XCTAssertEqual(error?.leftChanged, false)
        XCTAssertEqual(oauth["refreshToken"] as? String, "b2")
        let copy = try XCTUnwrap(store.load(.claudeCode, keyB))
        XCTAssertEqual(ClaudeCodeLogin.parts(of: copy.payload)?.refreshToken, "b2")
        XCTAssertEqual((config["oauthAccount"] as? [String: Any])?["accountUuid"] as? String, "acct-b")
    }

    func test_anItemThatCannotBeReadIsNotReplacedByOlderTokens() async throws {
        try await signInBoth()
        let renewed = json(["claudeAiOauth": claudeOAuth(account: "acct-b", org: "org-b", refresh: "b2")])
        let unread = UnreadItem(wrapped: item, renewed: renewed)

        let error = await assertRefused(try await seat(item: unread).change(to: keyA, ending: .none))

        XCTAssertEqual(error?.leftChanged, true)
        XCTAssertEqual(oauth["refreshToken"] as? String, "b2")
    }

    /// The daemon renews the old account's tokens right after the write, and the next two reads fail.
    private final class UnreadItem: LoginItem, @unchecked Sendable {
        let wrapped: any LoginItem, renewed: Data
        private var failures = 0

        init(wrapped: any LoginItem, renewed: Data) { (self.wrapped, self.renewed) = (wrapped, renewed) }

        func read() throws -> Data? {
            if failures > 0 { failures -= 1; throw SeatError("The Keychain didn't answer.") }
            return try wrapped.read()
        }

        func write(_ data: Data) throws { try wrapped.write(renewed); failures = 2 }
        func delete() throws { try wrapped.delete() }
        func modifiedAt() throws -> Date? { try wrapped.modifiedAt() }
        func serviceHasItem() throws -> Bool { try wrapped.serviceHasItem() }
    }

    func test_aSignInThatCannotBeSavedIsNeverReplaced() async throws {
        try await signInBoth()
        await assertRefused(
            try await seat(store: RefusingStore(wrapped: store)).change(to: keyA, ending: .none), "couldn't be saved")
        XCTAssertEqual(oauth["refreshToken"] as? String, "b1")

        try item.write(json(["claudeAiOauth": ["accessToken": "x", "refreshToken": "r"]]))
        try write(json([:]), to: configURL)
        await assertRefused(try await seat().change(to: keyA, ending: .none), "couldn't be determined")
        XCTAssertEqual(oauth["refreshToken"] as? String, "r")

        try item.write(json(["claudeAiOauth": ["accessToken": "x", "accountUuid": "acct-c", "organizationUuid": "o"]]))
        await assertRefused(try await seat().change(to: keyA, ending: .none), "Log out of Claude Code, then try again.")
        XCTAssertEqual(oauth["accountUuid"] as? String, "acct-c")
    }

    func test_aSignedOutClaudeCodeTakesASavedAccount() async throws {
        try signIn("acct-a", "org-a", refresh: "a1")
        try await seat().capture()
        try item.delete()

        _ = try await seat().change(to: keyA, ending: .none)

        XCTAssertEqual(oauth["refreshToken"] as? String, "a1")
    }

    /// A's copy was saved between the two writes of its first sign-in.
    private func saveAWithoutSettings() throws {
        let tokens = ClaudeCodeLogin(oauth: claudeOAuth(account: "acct-a", org: "org-a", refresh: "a1"), account: nil)
        try store.save(.claudeCode, identity: "acct-a/org-a", payload: tokens.payload(), now: Date())
    }

    func test_aCopyWithoutSettingsLeavesNoneOfTheOldAccount() async throws {
        try saveAWithoutSettings()
        try signIn("acct-b", "org-b", refresh: "b1")
        var edited = config
        edited["theme"] = "dark"
        try write(json(edited), to: configURL)

        let state = try await seat().change(to: keyA, ending: .none)

        XCTAssertEqual(state.current, [keyA])
        XCTAssertNil(state.problem)
        XCTAssertNil(config["oauthAccount"])
        XCTAssertEqual(config["theme"] as? String, "dark")
        try await seat().capture()
        _ = try await seat().change(to: keyB, ending: .none)
        XCTAssertEqual((config["oauthAccount"] as? [String: Any])?["accountUuid"] as? String, "acct-b")
    }

    func test_aCopyThatNamesAnotherAccountIsNotUsed() async throws {
        try await signInBoth()
        let wrong = ClaudeCodeLogin(oauth: claudeOAuth(account: "acct-x", org: "org-x", refresh: "x"), account: nil)
        store.write(SavedSignIn(identity: "acct-a/org-a", savedAt: Date(), payload: try wrong.payload()), .claudeCode, marks: SavedMarks())

        await assertRefused(try await seat().change(to: keyA, ending: .none), "damaged")
        XCTAssertEqual(oauth["refreshToken"] as? String, "b1")
    }

    // MARK: Two halves

    func test_tokensAndSettingsOfTwoAccountsAreNeverSaved() async throws {
        try await signInBoth()
        try await seat().capture()
        let (copyA, copyB) = (store.load(.claudeCode, keyA), store.load(.claudeCode, keyB))
        // B's tokens next to A's settings.
        var mixed = config
        mixed["oauthAccount"] = ["accountUuid": "acct-a", "organizationUuid": "org-a"]
        try write(json(mixed), to: configURL)

        await assertRefused(try await seat().capture(), "doesn't match its settings")
        await assertRefused(try await seat().change(to: keyA, ending: .none), "doesn't match its settings")
        let state = await seat().inspect()
        XCTAssertTrue(state.problem?.contains("doesn't match its settings") == true)
        XCTAssertEqual(store.load(.claudeCode, keyA), copyA)
        XCTAssertEqual(store.load(.claudeCode, keyB), copyB)
        XCTAssertEqual(oauth["refreshToken"] as? String, "b1")
    }

    func test_tokensWithoutIdsAreNotSavedForAnotherAccount() async throws {
        try await signInBoth()
        try await seat().capture()
        let copyA = store.load(.claudeCode, keyA)
        // B's tokens in the older format, which only the settings name: they say A.
        try item.write(json(["claudeAiOauth": ["accessToken": "x", "refreshToken": "b1"]]))
        try write(json(["oauthAccount": ["accountUuid": "acct-a", "organizationUuid": "org-a"]]), to: configURL)

        await assertRefused(try await seat().capture(), "a different account")
        await assertRefused(try await seat().change(to: keyB, ending: .none), "a different account")
        XCTAssertEqual(store.load(.claudeCode, keyA), copyA)
    }

    func test_aCopyOfTwoAccountsIsNotUsed() async throws {
        try await signInBoth()
        let mixed = ClaudeCodeLogin(
            oauth: claudeOAuth(account: "acct-a", org: "org-a", refresh: "a1"),
            account: ["accountUuid": "acct-b", "organizationUuid": "org-b"])
        store.write(SavedSignIn(identity: "acct-a/org-a", savedAt: Date(), payload: try mixed.payload()), .claudeCode, marks: SavedMarks())

        await assertRefused(try await seat().change(to: keyA, ending: .none), "damaged")
        XCTAssertEqual(oauth["refreshToken"] as? String, "b1")
    }

    /// The daemon can write the old account's renewed tokens back after the settings already name the new one.
    func test_tokensRenewedDuringTheWriteKeepTheirOwnSettings() async throws {
        try await signInBoth()
        let renewed = json(["claudeAiOauth": claudeOAuth(account: "acct-b", org: "org-b", refresh: "b2")])

        await assertRefused(try await seat(item: FaultyItem(item, [.stores(renewed)])).change(to: keyA, ending: .none))

        let copy = try XCTUnwrap(store.load(.claudeCode, keyB))
        XCTAssertEqual(ClaudeCodeLogin.parts(of: copy.payload)?.account?["accountUuid"] as? String, "acct-b")
        XCTAssertEqual(ClaudeCodeLogin.parts(of: copy.payload)?.refreshToken, "b2")
    }

    // MARK: A change that was cut short

    /// Both accounts have copies, and the change from B to A stopped after the Keychain item was written.
    private func stopBetweenTheTwo(named: Bool = true) async throws {
        try await signInBoth()
        try await seat().capture()
        var tokens = claudeOAuth(account: "acct-a", org: "org-a", refresh: "a1")
        if !named {
            tokens["accountUuid"] = nil
            tokens["organizationUuid"] = nil
        }
        try item.write(json(["claudeAiOauth": tokens]))
        try home.journal.begin(.claudeCode, from: keyB, to: keyA, now: Date())
    }

    private var configEmail: String? { (config["oauthAccount"] as? [String: Any])?["emailAddress"] as? String }

    func test_theRecordIsThereBeforeAnythingIsReplaced() async throws {
        try await signInBoth()
        let journal = home.journal
        let (from, to) = (keyB, keyA)
        let watched = WatchedItem(wrapped: item) {
            let entry = try? journal.entry(.claudeCode)
            XCTAssertEqual(entry?.previous, from)
            XCTAssertEqual(entry?.target, to)
            XCTAssertEqual(entry?.phase, .changing)
        }
        try await home.controller(seat(item: watched)).change(.claudeCode, to: keyA, ending: .none)
        XCTAssertNil(try journal.entry(.claudeCode))
    }

    func test_aStopBetweenTheTokensAndTheSettingsIsFinished() async throws {
        for named in [true, false] {
            try await stopBetweenTheTwo(named: named)
            let before = [store.load(.claudeCode, keyA)?.payload, store.load(.claudeCode, keyB)?.payload]
            let tokens = try item.read()

            let problems = await home.controller(seat()).recover()

            XCTAssertTrue(problems.isEmpty, "\(problems)")
            XCTAssertEqual(configEmail, "acct-a@example.com")
            XCTAssertEqual(try item.read(), tokens, "the tokens in use are the newest there are")
            XCTAssertEqual([store.load(.claudeCode, keyA)?.payload, store.load(.claudeCode, keyB)?.payload], before)
            XCTAssertNil(try home.journal.entry(.claudeCode))
        }
    }

    func test_aStopBeforeTheOldSettingsWereRemovedIsFinished() async throws {
        try saveAWithoutSettings()
        try signIn("acct-b", "org-b", refresh: "b1")
        try await seat().capture()
        try item.write(json(["claudeAiOauth": claudeOAuth(account: "acct-a", org: "org-a", refresh: "a1")]))
        try home.journal.begin(.claudeCode, from: keyB, to: keyA, now: Date())
        let settings = config

        // Someone CrossBar has no copy of.
        try write(json(["oauthAccount": ["accountUuid": "acct-z", "organizationUuid": "org-z"]]), to: configURL)
        var problems = await home.controller(seat()).recover()
        XCTAssertNotNil(problems[.claudeCode])
        XCTAssertNotNil(config["oauthAccount"])

        try write(json(settings), to: configURL)
        problems = await home.controller(seat()).recover()
        XCTAssertTrue(problems.isEmpty, "\(problems)")
        XCTAssertNil(config["oauthAccount"])
        XCTAssertEqual(oauth["refreshToken"] as? String, "a1")
    }

    func test_aStopWhileThePreviousTokensWereBackIsUndone() async throws {
        try await stopBetweenTheTwo()
        try signIn("acct-b", "org-b", refresh: "b1")
        var mixed = config
        mixed["oauthAccount"] = ["accountUuid": "acct-a", "organizationUuid": "org-a"]
        try write(json(mixed), to: configURL)

        let problems = await home.controller(seat()).capture()

        XCTAssertTrue(problems.isEmpty, "\(problems)")
        XCTAssertEqual(configEmail, "acct-b@example.com")
        XCTAssertEqual(oauth["refreshToken"] as? String, "b1")
    }

    func test_runningSessionsPostponeTheRest() async throws {
        try await stopBetweenTheTwo()
        try startSession(10, entrypoint: "cli")
        processes.set([.fake(10, "/usr/local/bin/claude")])

        let problems = await home.controller(seat()).recover()

        XCTAssertTrue(problems[.claudeCode]?.contains("close") == true, "\(problems)")
        XCTAssertEqual(configEmail, "acct-b@example.com")
        XCTAssertNotNil(try home.journal.entry(.claudeCode))
    }

    func test_tokensNobodyCanNameStayInDoubtUntilSomeoneSignsIn() async throws {
        try await stopBetweenTheTwo(named: false)
        // Renewed before CrossBar was opened again.
        try item.write(json(["claudeAiOauth": ["accessToken": "x", "refreshToken": "renewed"]]))
        let before = [store.load(.claudeCode, keyA), store.load(.claudeCode, keyB)]
        let controller = home.controller(seat())

        var problems = await controller.capture()
        XCTAssertNotNil(problems[.claudeCode])
        XCTAssertEqual([store.load(.claudeCode, keyA), store.load(.claudeCode, keyB)], before)

        try signIn("acct-b", "org-b", refresh: "b9")
        problems = await controller.capture()
        XCTAssertTrue(problems.isEmpty, "\(problems)")
        XCTAssertEqual(store.load(.claudeCode, keyB).flatMap { ClaudeCodeLogin.parts(of: $0.payload) }?.refreshToken, "b9")
    }

    // MARK: Running sessions

    func test_runningSessionsRefuseThePlanAndTheChange() async throws {
        try await signInBoth()
        try startSession(10, entrypoint: "cli")
        try startSession(11, entrypoint: "claude-vscode")
        processes.set([.fake(10, "/usr/local/bin/claude"), .fake(11, "/usr/local/bin/claude")])

        let plan = await seat().plan(keyA)
        XCTAssertEqual(plan.refusal, "2 Claude Code sessions are running. Close them, then try again.")
        XCTAssertFalse(plan.canChange)
        await assertRefused(try await seat().change(to: keyA, ending: .none), "2 Claude Code sessions are running. Close them, then try again.")
        XCTAssertEqual(oauth["refreshToken"] as? String, "b1")
    }

    func test_aSessionThatStartsAfterThePlanStillRefuses() async throws {
        try await signInBoth()
        try startSession(10, entrypoint: "cli")
        processes.setAfterNextLook([.fake(10, "/usr/local/bin/claude")])

        let plan = await seat().plan(keyA)
        XCTAssertNil(plan.refusal)
        await assertRefused(try await seat().change(to: keyA, ending: .none), "Claude Code session")
        XCTAssertEqual(oauth["refreshToken"] as? String, "b1")
    }

    func test_anUnreadableProcessListRefuses() async throws {
        try await signInBoth()
        processes.makeUnreadable()

        await assertRefused(try await seat().change(to: keyA, ending: .none), "couldn't read the list")
        XCTAssertEqual(oauth["refreshToken"] as? String, "b1")
    }

    private func newSignIn(_ account: String, _ org: String, refresh: String, namesAccount: Bool = true) throws -> NewSignIn {
        var oauth = claudeOAuth(account: account, org: org, refresh: refresh)
        if !namesAccount { oauth["accountUuid"] = nil }
        let login = ClaudeCodeLogin(
            oauth: oauth, account: ["accountUuid": account, "organizationUuid": org, "emailAddress": "\(account)@example.com"])
        return NewSignIn(app: .claudeCode, identity: "\(account)/\(org)", payload: try login.payload(), email: login.email)
    }

    private func copyToken(_ key: AccountKey) -> String? {
        store.load(.claudeCode, key).flatMap { ClaudeCodeLogin.parts(of: $0.payload) }?.refreshToken
    }

    func test_preparingChangesNothingAndSavesTheCurrentSignIn() async throws {
        try signIn("acct-a", "org-a", refresh: "a1")
        let before = try item.read()
        try await seat().prepareSignIn(keyB)
        XCTAssertEqual(copyToken(keyA), "a1")
        XCTAssertEqual(try item.read(), before)
        await assertRefused(try await seat(store: RefusingStore(wrapped: MemorySignInStore())).prepareSignIn(keyB), "couldn't be saved")

        try startSession(10, entrypoint: "cli")
        processes.set([.fake(10, "/usr/local/bin/claude")])
        await assertRefused(try await seat().prepareSignIn(keyB), "Claude Code session")
    }

    func test_aNewSignInReplacesOnlyTheSignIn() async throws {
        try item.write(json(["mcpOAuth": ["server": ["accessToken": "mcp"]]]))
        try write(json(["theme": "dark"]), to: configURL)
        try signIn("acct-a", "org-a", refresh: "a1")
        let (journal, from, to) = (home.journal, keyA, keyB)
        let watched = WatchedItem(wrapped: item) {
            let entry = try? journal.entry(.claudeCode)
            XCTAssertEqual(entry?.previous, from)
            XCTAssertEqual(entry?.target, to)
        }

        let state = try await home.controller(seat(item: watched)).adopt(newSignIn("acct-b", "org-b", refresh: "b1"), mayQuit: false)

        XCTAssertEqual(state.current, [keyB])
        XCTAssertEqual(state.ready, [keyA, keyB])
        XCTAssertEqual(oauth["refreshToken"] as? String, "b1")
        XCTAssertEqual(configEmail, "acct-b@example.com")
        XCTAssertEqual(config["theme"] as? String, "dark")
        XCTAssertNotNil(object(try item.read())["mcpOAuth"])
        XCTAssertEqual(copyToken(keyA), "a1")
        XCTAssertEqual(copyToken(keyB), "b1")
        XCTAssertNil(try home.journal.entry(.claudeCode))
    }

    func test_aNewSignInOfTheAccountInUseReplacesTheOldOne() async throws {
        try signIn("acct-a", "org-a", refresh: "a1")
        let controller = home.controller(seat())
        await controller.capture()
        try await controller.adopt(newSignIn("acct-a", "org-a", refresh: "a2"), mayQuit: false)
        await controller.capture()
        XCTAssertEqual(oauth["refreshToken"] as? String, "a2")
        XCTAssertEqual(copyToken(keyA), "a2")
    }

    /// Signing in again is how the user gets out of these, so they must not stop it.
    func test_aBrokenSignInOfTheAccountInUseCanBeReplaced() async throws {
        for breaksConfig in [true, false] {
            try signIn("acct-a", "org-a", refresh: "")
            if breaksConfig { try write(json(["oauthAccount": ["accountUuid": "acct-b", "organizationUuid": "org-b"]]), to: configURL) }
            let controller = home.controller(seat())
            try await controller.prepare(keyA, .claudeCode)
            let state = try await controller.adopt(newSignIn("acct-a", "org-a", refresh: "a2"), mayQuit: false)
            XCTAssertNil(state.problem)
            XCTAssertEqual(oauth["refreshToken"] as? String, "a2")
            XCTAssertEqual(configEmail, "acct-a@example.com")
        }
    }

    func test_aNewSignInThatHasToWaitIsKeptOnlyForAnotherAccount() async throws {
        try signIn("acct-a", "org-a", refresh: "a1")
        try startSession(10, entrypoint: "cli")
        processes.set([.fake(10, "/usr/local/bin/claude")])
        let before = try item.read()
        let controller = home.controller(seat())
        await assertRefused(
            try await controller.adopt(newSignIn("acct-b", "org-b", refresh: "b1"), mayQuit: false),
            "A Claude Code session is running. Close it, then try again. Your sign-in was saved, so you can choose this account later.")
        await assertRefused(
            try await controller.adopt(newSignIn("acct-a", "org-a", refresh: "a2"), mayQuit: false),
            "A Claude Code session is running. Close it, then try again.")
        await controller.capture()
        XCTAssertEqual(try item.read(), before)
        XCTAssertEqual(copyToken(keyA), "a1")
        XCTAssertEqual(copyToken(keyB), "b1")

        processes.set([])
        try await controller.change(.claudeCode, to: keyB, ending: .none)
        XCTAssertEqual(oauth["refreshToken"] as? String, "b1")
    }

    func test_aNewSignInThatCannotBeWrittenPutsTheOldOneBack() async throws {
        for (account, org) in [("acct-a", "org-a"), ("acct-b", "org-b")] {
            store = MemorySignInStore()
            try signIn("acct-a", "org-a", refresh: "a1")
            let before = try item.read()
            let new = try newSignIn(account, org, refresh: "n1")
            await assertRefused(try await seat(item: FaultyItem(item, [.refuses])).adopt(new, mayQuit: false), "Keychain")
            XCTAssertEqual(try item.read(), before)

            // The Keychain takes it and the settings don't, so the first half has to be undone.
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: home.url.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.url.path) }
            let error = await assertRefused(try await seat().adopt(new, mayQuit: false), "couldn't be updated")
            XCTAssertEqual(error?.leftChanged, false)
            XCTAssertEqual(oauth["refreshToken"] as? String, "a1")
            XCTAssertEqual(configEmail, "acct-a@example.com")
            XCTAssertEqual(copyToken(keyA), "a1")
        }
    }

    /// The daemon renews the old sign-in at the very moment it is replaced.
    func test_tokensRenewedDuringAFailedSignInAreKept() async throws {
        try signIn("acct-a", "org-a", refresh: "a1")
        let renewed = json(["claudeAiOauth": claudeOAuth(account: "acct-a", org: "org-a", refresh: "a2")])
        await assertRefused(
            try await seat(item: FaultyItem(item, [.stores(renewed)])).adopt(newSignIn("acct-b", "org-b", refresh: "b1"), mayQuit: false),
            "sign-in couldn't be updated. Your sign-in was saved, so you can choose this account later.")
        XCTAssertEqual(oauth["refreshToken"] as? String, "a2")
        XCTAssertEqual(copyToken(keyA), "a2")
        XCTAssertEqual(configEmail, "acct-a@example.com")
    }

    /// The tokens of some sign-ins name no one, so only the settings tell whose they are.
    func test_aSignInAgainThatWasCutShortHoldsNothingUp() async throws {
        try signIn("acct-a", "org-a", refresh: "a1")
        try await seat().capture()
        try home.journal.begin(.claudeCode, from: keyA, to: keyA, now: Date())
        let new = try XCTUnwrap(ClaudeCodeLogin.parts(of: newSignIn("acct-a", "org-a", refresh: "a2", namesAccount: false).payload))
        try item.write(json(["claudeAiOauth": new.oauth]))

        let controller = home.controller(seat())
        let problems = await controller.capture()
        XCTAssertTrue(problems.isEmpty, "\(problems)")
        XCTAssertEqual(copyToken(keyA), "a2")
        XCTAssertNil(try home.journal.entry(.claudeCode))
    }

    func test_theAddressComesFromTheSettingsOrTheCopy() async throws {
        try await signInBoth()
        var found = await (seat().address(of: keyB), seat().address(of: keyA))
        XCTAssertEqual(found.0, "acct-b@example.com")
        XCTAssertEqual(found.1, "acct-a@example.com")
        // Settings of another account say nothing about the tokens' one.
        try write(json(["oauthAccount": ["accountUuid": "acct-c", "emailAddress": "c@example.com"]]), to: configURL)
        found = await (seat().address(of: keyB), nil)
        XCTAssertNil(found.0)
    }

    func test_aSignInThatWasCutShortIsFinished() async throws {
        try signIn("acct-a", "org-a", refresh: "a1")
        try await seat().capture()
        try item.write(json(["mcpOAuth": ["server": "x"]]))
        try home.journal.begin(.claudeCode, from: keyA, to: nil, now: Date())

        let problems = await home.controller(seat()).recover()

        XCTAssertTrue(problems.isEmpty, "\(problems)")
        XCTAssertNil(config["oauthAccount"])
        XCTAssertNotNil(object(try item.read())["mcpOAuth"])
        XCTAssertNotNil(store.load(.claudeCode, keyA))
    }

    /// Nothing says that Claude Code's own logout ended the copy, so it is still offered.
    func test_anAccountLostWithoutCrossBarStaysReady() async throws {
        try await signInBoth()
        let controller = home.controller(seat())
        await controller.capture()
        try item.delete()
        await controller.capture()
        let state = await controller.state(of: .claudeCode)
        XCTAssertEqual(state?.ready, [keyA, keyB])
    }
}

final class ClaudeCodeSessionsTests: XCTestCase {
    private var home: TestHome!
    private let started = Date(timeIntervalSince1970: 1_798_282_830)

    override func setUp() { home = TestHome() }
    override func tearDown() { home.tearDown() }

    private func session(_ pid: Int32, _ entries: [String: Any]) throws {
        try write(json(entries.merging(["pid": Int(pid)]) { $1 }), to: home.url.appendingPathComponent("\(pid).json"))
    }

    private func running(_ list: [RunningProcess]) throws -> ClaudeCodeSessions.Running {
        let processes = FakeProcesses()
        processes.set(list)
        return try ClaudeCodeSessions(folder: home.url, processes: processes).running()
    }

    private func text(_ date: Date, _ zone: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: zone)
        formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        return formatter.string(from: date)
    }

    func test_everySessionThatUsesTheTerminalSignInCounts() throws {
        for (pid, entrypoint) in [(1, "cli"), (2, "claude-vscode"), (3, "sdk-cli"), (4, "sdk-ts")] {
            try session(Int32(pid + 10), ["entrypoint": entrypoint])
        }
        try session(15, [:])
        let found = try running((11...15).map { .fake($0, "/usr/local/bin/claude") })
        XCTAssertEqual(found, .init(terminal: 5, claudeApp: 0))
    }

    func test_onlySessionsTheClaudeAppStartedAreItsOwn() throws {
        try session(20, ["entrypoint": "claude-desktop"])
        // Started from a terminal that inherited the variable.
        try session(21, ["entrypoint": "claude-desktop"])
        let bundled = "/Users/example/Library/Application Support/Claude/claude-code/a/claude.app/Contents/MacOS/claude"
        let found = try running([
            .fake(5, "/Applications/Claude.app/Contents/MacOS/Claude"),
            .fake(6, "/Applications/Claude.app/Contents/Helpers/disclaimer", parent: 5),
            .fake(20, bundled, parent: 6), .fake(21, bundled, parent: 1)
        ])
        XCTAssertEqual(found, .init(terminal: 1, claudeApp: 1))
    }

    func test_aSessionThatMayBeTheClaudeAppsIsNotTakenForATerminals() throws {
        try session(20, ["entrypoint": "claude-desktop"])
        // macOS didn't say which program its parent runs.
        XCTAssertThrowsError(try running([.fake(6, ""), .fake(20, "/x/claude", parent: 6)]))
        try session(20, ["entrypoint": "cli"])
        XCTAssertEqual(try running([.fake(6, ""), .fake(20, "/x/claude", parent: 6)]), .init(terminal: 1, claudeApp: 0))
    }

    func test_aFileWhoseProcessIsGoneOrAnotherOneDoesNotCount() throws {
        try session(30, ["entrypoint": "cli"])
        try session(31, ["entrypoint": "cli", "procStart": text(started, "UTC")])
        try session(32, ["entrypoint": "cli", "procStart": text(started, "UTC")])
        try session(33, ["entrypoint": "cli", "procStart": "someday"])
        let found = try running([
            .fake(31, "/usr/local/bin/claude", started: started.addingTimeInterval(0.4)),
            .fake(32, "/usr/bin/vim", started: started.addingTimeInterval(90)),
            .fake(33, "/usr/local/bin/claude", started: started)
        ])
        XCTAssertEqual(found.terminal, 2, "31 matches, 33 can't be compared")
    }

    func test_theDaemonDoesNotCount() throws {
        try session(40, [:])
        XCTAssertEqual(try running([.fake(40, "/usr/local/bin/claude", ["daemon", "run"])]).terminal, 0)
        XCTAssertEqual(try running([.fake(40, "/usr/local/bin/claude", ["-p", "daemon run"])]).terminal, 1)
    }

    func test_anUnreadableFileBlocksCountingWhileItsProcessLives() throws {
        try write(Data("{".utf8), to: home.url.appendingPathComponent("50.json"))
        try write(Data("secret".utf8), to: home.url.appendingPathComponent("51.abc.key"))
        let live = RunningProcess.fake(50, "/usr/local/bin/claude")
        XCTAssertThrowsError(try running([live])) {
            XCTAssertEqual($0.localizedDescription, "CrossBar couldn't check Claude Code sessions. Try again.")
        }
        XCTAssertEqual(try running([.fake(51, "/usr/local/bin/claude")]), .init())
        XCTAssertEqual(try running([.fake(50, "/usr/local/bin/claude", ["daemon", "run"])]), .init())
        let file = home.url.appendingPathComponent("50.json")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        XCTAssertThrowsError(try running([live]))
        XCTAssertEqual(try running([]), .init())
    }

    func test_transcriptsTellWhichAppsWereUsedInTheLast30Days() async throws {
        let project = home.url.appendingPathComponent("projects/p", isDirectory: true)
        func transcript(_ name: String, _ entrypoint: String?, daysAgo: Double) throws {
            let url = project.appendingPathComponent(name)
            let value = entrypoint.map { #","entrypoint":"\#($0)""# } ?? ""
            try write(Data("{\"type\":\"user\"\(value)}\n".utf8), to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-daysAgo * 86_400)], ofItemAtPath: url.path)
        }
        try transcript("a.jsonl", "claude-desktop", daysAgo: 1)
        try transcript("b.jsonl", "cli", daysAgo: 40)
        try transcript("c.jsonl", nil, daysAgo: 1)
        let transcripts = ClaudeTranscripts(folder: home.url.appendingPathComponent("projects"), now: { Date() })
        let found = await transcripts.recentEntrypoints()
        XCTAssertEqual(found, ["claude-desktop"])
    }
}

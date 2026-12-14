import Foundation
import os
import XCTest
@testable import CrossBarSwitch

/// Claude Code's Keychain item, held in memory.
final class MemoryKeychain: ClaudeKeychain {
    private let item = OSAllocatedUnfairLock<Data?>(initialState: nil)

    func read() throws -> Data? { item.withLock { $0 } }

    func write(_ data: Data) throws { item.withLock { $0 = data } }

    func set(_ object: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: object)
        item.withLock { $0 = data }
    }

    var object: [String: Any] {
        (try! JSONSerialization.jsonObject(with: item.withLock { $0 }!)) as! [String: Any]
    }
}

final class FakeDesktop: ManagedApp {
    private let state = OSAllocatedUnfairLock(initialState: (running: false, opened: 0, quits: 0))

    init(running: Bool) { state.withLock { $0.running = running } }

    func isRunning() async -> Bool { state.withLock { $0.running } }
    func requestQuit() async { state.withLock { $0.running = false; $0.quits += 1 } }
    func open() async throws { state.withLock { $0.running = true; $0.opened += 1 } }

    var opened: Int { state.withLock { $0.opened } }
    var quits: Int { state.withLock { $0.quits } }
}

private func jwt(_ claims: [String: Any]) -> String {
    let payload = try! JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys]).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    return "e30.\(payload).sig"
}

private func codexAuth(account: String, email: String, refresh: String) -> Data {
    let object: [String: Any] = [
        "auth_mode": "chatgpt",
        "OPENAI_API_KEY": NSNull(),
        "tokens": [
            "id_token": jwt(["email": email, "https://api.openai.com/auth": ["chatgpt_account_id": account]]),
            "access_token": "access-\(account)",
            "refresh_token": refresh,
            "account_id": account
        ]
    ]
    return try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
}

private func claudeOAuth(account: String, org: String, refresh: String) -> [String: Any] {
    ["accessToken": "access-\(account)", "refreshToken": refresh, "expiresAt": 1_900_000_000_000,
     "scopes": ["user:inference", "user:profile"], "accountUuid": account, "organizationUuid": org]
}

final class SignInSwitcherTests: XCTestCase {
    private var home: TestHome!
    private var keychain: MemoryKeychain!
    private var desktop: FakeDesktop!
    private var cliCount = 0
    private var switcher: SignInSwitcher!

    private var configURL: URL { home.url.appendingPathComponent(".claude.json") }
    private var authURL: URL { home.url.appendingPathComponent(".codex/auth.json") }

    override func setUp() {
        home = TestHome()
        keychain = MemoryKeychain()
        makeSwitcher(desktopRunning: false)
    }

    override func tearDown() { home.tearDown() }

    private func makeSwitcher(desktopRunning: Bool) {
        desktop = FakeDesktop(running: desktopRunning)
        let count = cliCount
        switcher = SignInSwitcher(
            claude: ClaudeCodeSignIn(
                paths: ClaudeCodePaths(service: "test", account: "test", config: configURL), keychain: keychain),
            // No Claude app is installed in this home, so Claude switches only move Claude Code.
            desktop: ClaudeDesktopSignIn(paths: .standard(home: home.url), app: FakeDesktop(running: false)),
            codex: CodexSignIn(
                paths: CodexPaths(home: home.url.appendingPathComponent(".codex")), desktop: desktop,
                cliCount: { count }, quitTimeout: .seconds(1), poll: .milliseconds(10)),
            root: home.url.appendingPathComponent("SignIns"))
    }

    private func signInClaude(account: String, org: String, refresh: String, email: String) throws {
        var item = (try? keychain.read()).flatMap { $0 }.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        item["claudeAiOauth"] = claudeOAuth(account: account, org: org, refresh: refresh)
        keychain.set(item)
        var config = (try? JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any]) ?? [:]
        config["oauthAccount"] = ["accountUuid": account, "organizationUuid": org, "emailAddress": email]
        try JSONSerialization.data(withJSONObject: config).write(to: configURL)
    }

    private func signInCodex(account: String, email: String, refresh: String) throws {
        try FileManager.default.createDirectory(at: authURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try codexAuth(account: account, email: email, refresh: refresh).write(to: authURL)
    }

    // MARK: Claude Code

    func test_claudeStatusNamesTheAccountAndSavesIt() throws {
        try signInClaude(account: "acct-a", org: "org-a", refresh: "r1", email: "a@example.com")

        let status = switcher.status(.claude)

        XCTAssertEqual(status.current, "acct-a/org-a")
        XCTAssertEqual(status.saved, ["acct-a/org-a"])
        XCTAssertFalse(status.canSwitch(to: "acct-a/org-a"))
    }

    func test_claudeSwitchReplacesOnlyTheSignInAndKeepsRenewedTokens() async throws {
        keychain.set(["mcpOAuth": ["server": ["accessToken": "mcp"]]])
        try signInClaude(account: "acct-a", org: "org-a", refresh: "a1", email: "a@example.com")
        _ = switcher.status(.claude)
        try signInClaude(account: "acct-b", org: "org-b", refresh: "b1", email: "b@example.com")
        _ = switcher.status(.claude)
        var config = try JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as! [String: Any]
        config["theme"] = "dark"
        try JSONSerialization.data(withJSONObject: config).write(to: configURL)
        // Claude Code renews B's tokens after CrossBar last saw them.
        try signInClaude(account: "acct-b", org: "org-b", refresh: "b2", email: "b@example.com")

        let outcome = try await switcher.switchAccount(.claude, identity: "acct-a/org-a")

        XCTAssertEqual(outcome, .switched)
        let item = keychain.object
        XCTAssertEqual((item["claudeAiOauth"] as? [String: Any])?["refreshToken"] as? String, "a1")
        XCTAssertNotNil(item["mcpOAuth"], "MCP servers' tokens stay in the item")
        config = try JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as! [String: Any]
        XCTAssertEqual((config["oauthAccount"] as? [String: Any])?["emailAddress"] as? String, "a@example.com")
        XCTAssertEqual(config["theme"] as? String, "dark")
        XCTAssertEqual(switcher.status(.claude).current, "acct-a/org-a")

        _ = try await switcher.switchAccount(.claude, identity: "acct-b/org-b")
        XCTAssertEqual((keychain.object["claudeAiOauth"] as? [String: Any])?["refreshToken"] as? String, "b2")
    }

    func test_claudeSwitchToTheSignedInAccountWritesNothing() async throws {
        try signInClaude(account: "acct-a", org: "org-a", refresh: "a1", email: "a@example.com")
        _ = switcher.status(.claude)

        let outcome = try await switcher.switchAccount(.claude, identity: "acct-a/org-a")

        XCTAssertEqual(outcome, .alreadyActive)
    }

    func test_switchToAnAccountWithNothingSavedIsRefused() async throws {
        try signInClaude(account: "acct-a", org: "org-a", refresh: "a1", email: "a@example.com")

        do {
            _ = try await switcher.switchAccount(.claude, identity: "acct-z/org-z")
            XCTFail("expected an error")
        } catch let error as SwitchError {
            XCTAssertTrue(error.message.contains("no saved sign-in for this account"))
        }
        XCTAssertEqual((keychain.object["claudeAiOauth"] as? [String: Any])?["accountUuid"] as? String, "acct-a")
    }

    func test_claudeKeychainRefusalLeavesTheConfigAlone() async throws {
        try signInClaude(account: "acct-a", org: "org-a", refresh: "a1", email: "a@example.com")
        _ = switcher.status(.claude)
        try signInClaude(account: "acct-b", org: "org-b", refresh: "b1", email: "b@example.com")
        let failing = RefusingKeychain(wrapped: keychain)
        let refusing = SignInSwitcher(
            claude: ClaudeCodeSignIn(paths: ClaudeCodePaths(service: "t", account: "t", config: configURL), keychain: failing),
            desktop: switcher.desktop, codex: switcher.codex, root: home.url.appendingPathComponent("SignIns"))

        await XCTAssertThrowsAsync(try await refusing.switchAccount(.claude, identity: "acct-a/org-a"))

        let config = try JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as! [String: Any]
        XCTAssertEqual((config["oauthAccount"] as? [String: Any])?["accountUuid"] as? String, "acct-b")
    }

    func test_claudePathsFollowClaudeConfigDir() {
        let home = URL(fileURLWithPath: "/Users/example")
        let plain = ClaudeCodePaths.standard(environment: ["USER": "example"], home: home, userName: "x")
        XCTAssertEqual(plain.service, "Claude Code-credentials")
        XCTAssertEqual(plain.account, "example")
        XCTAssertEqual(plain.config.path, "/Users/example/.claude.json")

        let custom = ClaudeCodePaths.standard(
            environment: ["USER": "a b", "CLAUDE_CONFIG_DIR": "/tmp/claude-work"], home: home, userName: "x")
        XCTAssertTrue(custom.service.hasPrefix("Claude Code-credentials-"))
        XCTAssertEqual(custom.service.count, "Claude Code-credentials-".count + 8)
        XCTAssertEqual(custom.account, "claude-code-user")
        XCTAssertEqual(custom.config.path, "/tmp/claude-work/.claude.json")
    }

    func test_claudeIdentityFallsBackToTheConfigAccount() {
        XCTAssertEqual(
            ClaudeCodeSignIn.identity(oauth: [:], account: ["accountUuid": "a", "organizationUuid": "o"]), "a/o")
        XCTAssertEqual(ClaudeCodeSignIn.identity(oauth: ["accountUuid": "a"], account: ["organizationUuid": "o"]), "a")
        XCTAssertNil(ClaudeCodeSignIn.identity(oauth: [:], account: nil))
    }

    // MARK: Codex

    func test_codexSwitchWritesTheSavedBytesAndReopensTheDesktopApp() async throws {
        try signInCodex(account: "acc-1", email: "one@example.com", refresh: "r1")
        _ = switcher.status(.codex)
        try signInCodex(account: "acc-2", email: "two@example.com", refresh: "r2")
        makeSwitcher(desktopRunning: true)
        XCTAssertEqual(switcher.status(.codex).current, "acc-2/two@example.com")

        let outcome = try await switcher.switchAccount(.codex, identity: "acc-1/one@example.com")

        XCTAssertEqual(outcome, .switched)
        XCTAssertEqual(try Data(contentsOf: authURL), codexAuth(account: "acc-1", email: "one@example.com", refresh: "r1"))
        XCTAssertEqual(desktop.quits, 1)
        XCTAssertEqual(desktop.opened, 1)
        let mode = try FileManager.default.attributesOfItem(atPath: authURL.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertTrue(switcher.status(.codex).canSwitch(to: "acc-2/two@example.com"))
    }

    func test_codexSwitchWaitsForTerminalSessions() async throws {
        try signInCodex(account: "acc-1", email: "one@example.com", refresh: "r1")
        _ = switcher.status(.codex)
        try signInCodex(account: "acc-2", email: "two@example.com", refresh: "r2")
        cliCount = 2
        makeSwitcher(desktopRunning: false)

        do {
            _ = try await switcher.switchAccount(.codex, identity: "acc-1/one@example.com")
            XCTFail("expected an error")
        } catch let error as SwitchError {
            XCTAssertTrue(error.message.contains("2 Codex sessions"))
        }
        XCTAssertEqual(try Data(contentsOf: authURL), codexAuth(account: "acc-2", email: "two@example.com", refresh: "r2"))
    }

    func test_codexAPIKeySignInNamesNoAccount() throws {
        try FileManager.default.createDirectory(at: authURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"OPENAI_API_KEY":"sk-test"}"#.utf8).write(to: authURL)

        let status = switcher.status(.codex)

        XCTAssertNil(status.current)
        XCTAssertNotNil(status.problem)
        XCTAssertTrue(status.saved.isEmpty)
    }

    func test_codexProcessCountSkipsAppServersAndOtherTerminals() {
        let ps = """
          10 ttys001 codex
          11 ttys002 /opt/homebrew/bin/codex resume
          12 ??      /Applications/Codex.app/Contents/Resources/codex app-server
          13 ttys003 /usr/local/bin/codex app-server --listen
          14 ttys004 vim codex.md
          99 ttys005 codex
        """
        XCTAssertEqual(CodexProcesses.interactiveCLICount(psOutput: ps, ownPID: 99), 2)
    }

    func test_oneSwitchAtATime() async throws {
        try signInClaude(account: "acct-a", org: "org-a", refresh: "a1", email: "a@example.com")
        _ = switcher.status(.claude)
        let held = try XCTUnwrap(SwitchLock.acquire(home.url.appendingPathComponent("SignIns/.lock")))

        await XCTAssertThrowsAsync(try await switcher.switchAccount(.claude, identity: "acct-a/org-a"))
        withExtendedLifetime(held) {}
    }
}

private struct RefusingKeychain: ClaudeKeychain {
    let wrapped: MemoryKeychain
    func read() throws -> Data? { try wrapped.read() }
    func write(_ data: Data) throws { throw SwitchError("refused") }
}

func XCTAssertThrowsAsync<T>(_ expression: @autoclosure () async throws -> T, file: StaticString = #filePath, line: UInt = #line) async {
    do {
        _ = try await expression()
        XCTFail("expected an error", file: file, line: line)
    } catch {}
}

import Foundation
import XCTest
@testable import CrossBarSeats

private func codexAuth(_ account: String, _ email: String, refresh: String) -> Data {
    json([
        "auth_mode": "chatgpt",
        "OPENAI_API_KEY": NSNull(),
        "tokens": [
            "id_token": jwt(["email": email, "https://api.openai.com/auth": ["chatgpt_account_id": account]]),
            "access_token": "access-\(account)", "refresh_token": refresh, "account_id": account
        ]
    ])
}

private let app = "/Applications/ChatGPT.app/Contents"

final class CodexSeatTests: XCTestCase {
    private var home: TestHome!
    private var desktop: FakeApp!
    private var processes: FakeProcesses!
    private var store: MemorySignInStore!

    private let one = codexAuth("acc-1", "one@example.com", refresh: "r1")
    private let two = codexAuth("acc-2", "two@example.com", refresh: "r2")
    private let keyOne = AccountKey(provider: "codex", identity: "acc-1/one@example.com")
    private let keyTwo = AccountKey(provider: "codex", identity: "acc-2/two@example.com")
    private var authURL: URL { home.url.appendingPathComponent(".codex/auth.json") }
    private var auth: Data? { try? Data(contentsOf: authURL) }

    override func setUp() {
        home = TestHome()
        desktop = FakeApp(running: false)
        processes = FakeProcesses()
        store = MemorySignInStore()
    }

    override func tearDown() { home.tearDown() }

    private func seat(store: (any SavedSignInStore)? = nil) -> CodexSeat {
        CodexSeat(
            folder: home.url.appendingPathComponent(".codex"), desktop: desktop, processes: processes,
            store: store ?? self.store, journal: home.journal, timing: .test, now: { Date() })
    }

    /// One has a copy and two is signed in.
    private func signInBoth() async throws {
        try write(one, to: authURL)
        try await seat().capture()
        try write(two, to: authURL)
    }

    func test_changeWritesTheSavedBytesAndReopensTheAppThatRan() async throws {
        try await signInBoth()
        let bundle = URL(fileURLWithPath: "/Applications/ChatGPT.app")
        desktop = FakeApp(running: [AppInstance(pid: 7, bundle: bundle)])
        let plan = await seat().plan(keyOne)
        XCTAssertEqual(plan.effect, .restartsApp)
        XCTAssertTrue(plan.canChange)

        let state = try await seat().change(to: keyOne)

        XCTAssertEqual(state.current, [keyOne])
        XCTAssertEqual(state.ready, [keyOne, keyTwo])
        XCTAssertEqual(auth, one)
        XCTAssertEqual(desktop.quits, [7])
        XCTAssertEqual(desktop.opened, [bundle])
        let mode = try FileManager.default.attributesOfItem(atPath: authURL.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func test_tokensRenewedWhileTheAppQuitsAreKept() async throws {
        try await signInBoth()
        desktop = FakeApp(running: true)
        let (url, renewed) = (authURL, codexAuth("acc-2", "two@example.com", refresh: "r3"))
        desktop.onQuit { try? renewed.write(to: url) }

        _ = try await seat().change(to: keyOne)

        XCTAssertEqual(store.load(.codex, keyTwo)?.payload, renewed)
    }

    func test_aClosedAppIsNotOpened() async throws {
        try await signInBoth()
        let plan = await seat().plan(keyOne)
        XCTAssertEqual(plan.effect, .immediate)
        _ = try await seat().change(to: keyOne)
        XCTAssertEqual(auth, one)
        XCTAssertTrue(desktop.opened.isEmpty)
    }

    func test_runningSessionsRefuseThePlanAndTheChange() async throws {
        try await signInBoth()
        desktop = FakeApp(running: true)
        processes.set([.fake(10, "/usr/local/bin/codex"), .fake(11, "/usr/local/bin/codex", ["exec", "fix it"])])

        let plan = await seat().plan(keyOne)
        XCTAssertTrue(plan.refusal?.contains("2 Codex sessions") == true, plan.refusal ?? "")
        await assertRefused(try await seat().change(to: keyOne), "2 Codex sessions")
        XCTAssertEqual(auth, two)
        XCTAssertTrue(desktop.quits.isEmpty)
    }

    func test_aSessionThatStartsWhileTheAppQuitsStopsTheChange() async throws {
        try await signInBoth()
        desktop = FakeApp(running: true)
        let processes = processes!
        desktop.onQuit { processes.set([.fake(10, "/usr/local/bin/codex")]) }

        await assertRefused(try await seat().change(to: keyOne), "Codex session")

        XCTAssertEqual(auth, two)
        XCTAssertEqual(desktop.opened.count, 1, "the app is opened again as it was")
    }

    func test_anAppThatStaysOpenChangesNothing() async throws {
        try await signInBoth()
        desktop = FakeApp(running: true)
        desktop.stayOpen()

        await assertRefused(try await seat().change(to: keyOne), "stayed open")
        XCTAssertEqual(auth, two)
    }

    func test_anAPIKeySignInNamesNobodyAndIsNeverReplaced() async throws {
        try await signInBoth()
        let key = Data(#"{"OPENAI_API_KEY":"sk-test"}"#.utf8)
        try write(key, to: authURL)

        let state = await seat().inspect()
        XCTAssertTrue(state.current.isEmpty)
        XCTAssertNotNil(state.problem)
        await assertRefused(try await seat().change(to: keyOne), "API key")
        XCTAssertEqual(auth, key)
    }

    func test_aSignInThatCannotBeSavedIsNeverReplaced() async throws {
        try await signInBoth()
        await assertRefused(try await seat(store: RefusingStore(wrapped: store)).change(to: keyOne), "could not save")
        XCTAssertEqual(auth, two)
    }

    func test_aSignInKeptInTheKeychainIsRefused() async throws {
        try await signInBoth()
        let config = home.url.appendingPathComponent(".codex/config.toml")
        try write(Data("model = \"x\"\ncli_auth_credentials_store = \"keyring\"\n".utf8), to: config)
        await assertRefused(try await seat().change(to: keyOne), "cli_auth_credentials_store")
        XCTAssertEqual(auth, two)

        try write(Data("cli_auth_credentials_store = \"file\"\n".utf8), to: config)
        let plan = await seat().plan(keyOne)
        XCTAssertNil(plan.refusal)
    }

    func test_aFailedWritePutsThePreviousSignInBack() async throws {
        try await signInBoth()
        let folder = authURL.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }

        let error = await assertRefused(try await seat().change(to: keyOne), "put back")

        XCTAssertEqual(error?.leftChanged, false)
        XCTAssertEqual(auth, two)
    }

    /// The file is replaced in one step, so it is always one whole sign-in.
    func test_aChangeThatWasCutShortLeavesAWholeSignIn() async throws {
        for signedIn in [one, two] {
            try await signInBoth()
            try write(signedIn, to: authURL)
            try home.journal.begin(.codex, from: keyTwo, to: keyOne, now: Date())
            let problems = await home.controller(seat()).capture()
            XCTAssertTrue(problems.isEmpty, "\(problems)")
            XCTAssertEqual(auth, signedIn)
            XCTAssertNil(try home.journal.entry(.codex))
        }

        try write(Data("{".utf8), to: authURL)
        try home.journal.begin(.codex, from: keyTwo, to: keyOne, now: Date())
        let problems = await home.controller(seat()).recover()
        XCTAssertNotNil(problems[.codex])
        XCTAssertNotNil(try home.journal.entry(.codex))
    }

    func test_signedOutCodexIsHiddenUntilThereIsACopy() async throws {
        desktop = FakeApp(running: [], installed: false)
        var state = await seat().inspect()
        XCTAssertEqual(state.presence, .notInstalled)
        try FileManager.default.createDirectory(at: authURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        state = await seat().inspect()
        XCTAssertEqual(state.presence, .unused)
        try await signInBoth()
        try FileManager.default.removeItem(at: authURL)
        state = await seat().inspect()
        XCTAssertEqual(state.presence, .inUse)
        XCTAssertEqual(state.ready, [keyOne])
        _ = try await seat().change(to: keyOne)
        XCTAssertEqual(auth, one)
    }

    func test_signingInSavesTheAccountItReplacesAndNamesTheCommand() async throws {
        try write(one, to: authURL)
        let step = try await seat().beginSignIn(keyTwo)
        guard case .runCommand(_, let command) = step else { return XCTFail("expected a command") }
        XCTAssertEqual(command, "codex login")
        XCTAssertEqual(store.load(.codex, keyOne)?.payload, one)
        XCTAssertEqual(auth, one)
    }

    func test_signingInIsRefusedWhileSessionsRun() async throws {
        try write(one, to: authURL)
        processes.set([.fake(10, "/usr/local/bin/codex")])

        await assertRefused(try await seat().beginSignIn(keyTwo), "Codex session")
        XCTAssertNil(store.load(.codex, keyOne))

        processes.set([])
        guard case .runCommand(let instruction, _) = try await seat().beginSignIn(keyTwo) else { return XCTFail("expected a command") }
        XCTAssertTrue(instruction.contains("Close every Codex session"), instruction)
    }

    func test_aRefreshTokenSavedForAnotherAccountIsNotSavedAgain() async throws {
        try await signInBoth()
        try write(codexAuth("acc-2", "two@example.com", refresh: "r1"), to: authURL)

        await assertRefused(try await seat().capture(), "another account")
        XCTAssertNil(store.load(.codex, keyTwo))
    }
}

final class CodexProcessesTests: XCTestCase {
    private func use(_ arguments: String...) -> CodexProcesses.Use { CodexProcesses.use(["codex"] + arguments) }

    func test_theCommandDecidesWhatCounts() {
        XCTAssertEqual(use(), .session)
        XCTAssertEqual(use("resume", "--last"), .session)
        XCTAssertEqual(use("fix the build"), .session)
        XCTAssertEqual(use("--", "exec-server"), .session)
        XCTAssertEqual(use("mcp-server"), .session, "an unknown command may use the sign-in")
        XCTAssertEqual(use("exec", "fix"), .task)
        XCTAssertEqual(use("-m", "gpt-5.5", "--search", "e", "fix"), .task)
        XCTAssertEqual(use("-c", "features.code_mode_host=true", "app-server"), .server)
        XCTAssertEqual(use("--config=a=b", "app-server"), .server)
        XCTAssertEqual(use("-c", "a=b", "exec-server"), .none)
        XCTAssertEqual(use("--version"), .none)
    }

    func test_theDesktopAppsChildrenAreLeftOutAndOthersAreNot() {
        let inApp = "\(app)/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
        let found = CodexProcesses([
            .fake(1, "/sbin/launchd", parent: 0),
            .fake(100, "\(app)/MacOS/ChatGPT"),
            .fake(101, "\(app)/Frameworks/Codex Framework.framework/Helpers/Codex (Service)", parent: 100),
            .fake(102, inApp, ["-c", "features.code_mode_host=true", "app-server"], parent: 101),
            .fake(103, inApp, ["-c", "a=b", "exec-server"], parent: 100),
            .fake(104, "\(app)/Resources/codex-cli/bin/codex-code-mode-host", parent: 102),
            // The same file, started in a terminal.
            .fake(110, "/bin/zsh"),
            .fake(111, inApp, parent: 110),
            // Homebrew's link, a background task, and an editor.
            .fake(112, "/opt/homebrew/Caskroom/codex/1/codex-aarch64-apple-darwin", ["exec", "x"]),
            .fake(113, "/Users/example/.vscode/extensions/openai.chatgpt-1/bin/codex", ["app-server"]),
            .fake(114, "/usr/bin/vim", ["/Codex/codex.md"])
        ])
        XCTAssertEqual(found.sessions, 1)
        XCTAssertEqual(found.tasks, 1)
        XCTAssertEqual(found.servers, 1)
    }

    func test_aServerTheAppLeftBehindCounts() {
        let found = CodexProcesses([.fake(102, "\(app)/Resources/codex", ["app-server"], parent: 1)])
        XCTAssertEqual(found.servers, 1)
        XCTAssertTrue(found.refusal?.contains("editor") == true)
    }

    func test_argumentsThatCannotBeReadCount() {
        var hidden = RunningProcess.fake(9, "/usr/local/bin/codex")
        hidden.arguments = nil
        XCTAssertEqual(CodexProcesses([hidden]).sessions, 1)
    }

    func test_argumentsAreReadWithoutTheEnvironment() {
        func bytes(_ count: UInt8, _ parts: [String]) -> ArraySlice<UInt8> {
            var bytes: [UInt8] = [count, 0, 0, 0]
            bytes += Array("/a b/codex".utf8)
            bytes += [0, 0, 0]
            for part in parts { bytes += Array(part.utf8) + [0] }
            return bytes[...]
        }
        XCTAssertEqual(LiveProcessList.parse(bytes(3, ["codex", "", "exec", "TOKEN=secret"])), ["codex", "", "exec"])
        XCTAssertNil(LiveProcessList.parse(bytes(5, ["codex"])))
    }
}

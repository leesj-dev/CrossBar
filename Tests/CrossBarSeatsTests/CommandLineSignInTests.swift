import CrossBarSystem
import Foundation
import XCTest
@testable import CrossBarSeats

/// Signs in with small shell scripts in place of `claude` and `codex`. Nothing here opens a browser, uses the
/// network or touches a Keychain.
final class CommandLineSignInTests: XCTestCase {
    private var home: TestHome!
    private var processes: FakeProcesses!
    private var programs: URL { home.url.appendingPathComponent("programs", isDirectory: true) }
    private var root: URL { home.url.appendingPathComponent("Application Support/SignIn", isDirectory: true) }
    /// Where the scripts write down what they were given, and what the made-up Keychain holds.
    private var notes: URL { home.url.appendingPathComponent("notes", isDirectory: true) }

    override func setUp() {
        home = TestHome()
        processes = FakeProcesses()
        try! FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
    }

    override func tearDown() { home.tearDown() }

    /// A Keychain item that a script can write too, because it is a file named after the service.
    private struct FileItem: LoginItem {
        let url: URL
        func read() throws -> Data? { try? Data(contentsOf: url) }
        func write(_ data: Data) throws { try data.write(to: url) }
        func delete() throws { if try serviceHasItem() { try FileManager.default.removeItem(at: url) } }
        func modifiedAt() throws -> Date? { nil }
        func serviceHasItem() throws -> Bool { FileManager.default.fileExists(atPath: url.path) }
    }

    private func signIn(limit: Duration = .seconds(20), shell: URL? = nil, codexApps: [URL] = []) -> CommandLineSignIn {
        let (notes, environment) = (notes, ["HOME": home.url.path, "USER": "test", "PATH": "/usr/bin:/bin"])
        return CommandLineSignIn(
            root: root,
            finder: ProgramFinder(
                codexApps: { codexApps }, folders: [programs], shell: shell, environment: environment, limit: .seconds(10)),
            environment: environment, item: { FileItem(url: notes.appendingPathComponent($0)) }, processes: processes,
            limit: limit, grace: .milliseconds(200))
    }

    @discardableResult
    private func script(_ name: String, _ body: String, in folder: URL? = nil) throws -> URL {
        let url = (folder ?? programs).appendingPathComponent(name)
        try write(Data("""
        #!/bin/sh
        NOTES='\(notes.path)'
        printf '%s\\n' "$@" > "$NOTES/arguments"
        /usr/bin/env > "$NOTES/environment"
        echo $$ > "$NOTES/pid"
        \(body)
        """.utf8), to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    private func note(_ name: String) -> String {
        ((try? String(contentsOf: notes.appendingPathComponent(name), encoding: .utf8)) ?? "").trimmingCharacters(in: .newlines)
    }

    private func waitForNote(_ name: String) async throws {
        for _ in 0..<1_000 where note(name).isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(note(name).isEmpty, name)
    }

    /// Nothing is left of a sign-in: no folder, no record of the program and no made-up Keychain item.
    private func assertNothingLeft(file: StaticString = #filePath, line: UInt = #line) throws {
        let left = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        XCTAssertEqual(left, [], file: file, line: line)
        let items = try FileManager.default.contentsOfDirectory(atPath: notes.path).filter { $0.hasPrefix("Claude Code") }
        XCTAssertEqual(items, [], file: file, line: line)
    }

    private func assertGone(_ pid: String, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(kill(try XCTUnwrap(Int32(pid)), 0), -1, "it still runs", file: file, line: line)
    }

    private static let claudeSignsIn = #"""
    ID=$(printf %s "$CLAUDE_CONFIG_DIR" | shasum -a 256 | cut -c1-8)
    printf '%s' '{"claudeAiOauth":{"accessToken":"at","refreshToken":"rt","accountUuid":"acct-a","organizationUuid":"org-a"}}' > "$NOTES/Claude Code-credentials-$ID"
    printf '%s' '{"userID":"x","oauthAccount":{"accountUuid":"acct-a","organizationUuid":"org-a","emailAddress":"a@example.com"}}' > "$CLAUDE_CONFIG_DIR/.claude.json"
    """#

    // MARK: A sign-in

    func test_claudeSignsInInAFolderOfItsOwnAndNothingIsLeft() async throws {
        setenv("ANTHROPIC_API_KEY", "sk-test", 1)
        defer { unsetenv("ANTHROPIC_API_KEY") }
        try script("claude", "stat -f %Lp \"$CLAUDE_CONFIG_DIR\" > \"$NOTES/mode\"\n" + Self.claudeSignsIn)

        let found = try await signIn().signIn(to: .claudeCode, email: "a@example.com")

        XCTAssertEqual(found.account, AccountKey(provider: "claude", identity: "acct-a/org-a"))
        XCTAssertEqual(found.email, "a@example.com")
        let login = try XCTUnwrap(ClaudeCodeLogin.parts(of: found.payload))
        XCTAssertEqual(login.refreshToken, "rt")
        XCTAssertEqual(login.account?["emailAddress"] as? String, "a@example.com")
        XCTAssertEqual(note("arguments"), "auth\nlogin\n--claudeai\n--email\na@example.com")
        XCTAssertEqual(note("mode"), "700")
        // `sh` adds a few of its own.
        let names = Set(note("environment").split(separator: "\n").map { String($0.prefix { $0 != "=" }) }).subtracting(["PWD", "SHLVL", "_"])
        XCTAssertTrue(names.isSubset(of: ["HOME", "USER", "PATH", "CLAUDE_CONFIG_DIR", "__CF_USER_TEXT_ENCODING"]), "\(names)")
        XCTAssertTrue(note("environment").contains("CLAUDE_CONFIG_DIR=\(root.path)/claudeCode\n"))
        try assertNothingLeft()
    }

    func test_codexSignsInWithTheProgramInsideItsApp() async throws {
        let bundle = home.url.appendingPathComponent("ChatGPT.app", isDirectory: true)
        let auth = json(["tokens": [
            "id_token": jwt(["email": "c@example.com", "https://api.openai.com/auth": ["chatgpt_account_id": "acc"]]),
            "access_token": "at", "refresh_token": "rt"
        ]])
        try auth.write(to: notes.appendingPathComponent("auth"))
        try script("codex", "exit 1")
        try script(
            "codex", #"[ -d "$CODEX_HOME" ] && cp "$NOTES/auth" "$CODEX_HOME/auth.json""#,
            in: bundle.appendingPathComponent("Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS"))

        let found = try await signIn(codexApps: [bundle]).signIn(to: .codex, email: "c@example.com")

        XCTAssertEqual(found.account, AccountKey(provider: "codex", identity: "acc/c@example.com"))
        XCTAssertEqual(found.payload, auth, "byte for byte")
        XCTAssertEqual(found.email, "c@example.com")
        XCTAssertEqual(note("arguments"), "login")
        try assertNothingLeft()
    }

    /// An address goes on the command line, so nothing that could be read as an option may.
    func test_onlyAnAddressIsFilledIn() async throws {
        try script("claude", Self.claudeSignsIn)
        for text in [nil, "", "Work", "--console@x.y", "a b@example.com", "a@b\n@c"] {
            _ = try await signIn().signIn(to: .claudeCode, email: text)
            XCTAssertEqual(note("arguments"), "auth\nlogin\n--claudeai", text ?? "nil")
        }
    }

    // MARK: Sign-ins that don't happen

    func test_aProgramThatFailsOrSignsNobodyInSaysSoAndQuotesNothing() async throws {
        for (body, text) in [
            ("echo secret-token >&2; exit 1", "The sign-in wasn't completed. Try again."), ("exit 0", "The new sign-in couldn't be read. Try again."),
            (#"printf '{"oauthAccount":{"accountUuid":"a"}}' > "$CLAUDE_CONFIG_DIR/.claude.json""#, "The new sign-in couldn't be read. Try again.")
        ] {
            try script("claude", body)
            let error = await assertRefused(try await signIn().signIn(to: .claudeCode, email: nil), text)
            XCTAssertEqual(error?.message.contains("secret"), false)
            XCTAssertEqual(error?.cause, body.hasSuffix("exit 1") ? "exit status 1" : nil)
            try assertNothingLeft()
        }
    }

    func test_cancellingEndsTheProgramAndLeavesNothing() async throws {
        // The second one doesn't end when it is asked to, and both have something to clear.
        for trap in ["", "trap '' TERM\n"] {
            try? FileManager.default.removeItem(at: notes.appendingPathComponent("ready"))
            try script("claude", trap + Self.claudeSignsIn + "\necho yes > \"$NOTES/ready\"\nwhile :; do sleep 0.05; done")
            let signIn = signIn()
            let task = Task { try await signIn.signIn(to: .claudeCode, email: nil) }
            try await waitForNote("ready")
            task.cancel()
            do {
                _ = try await task.value
                XCTFail("it was cancelled")
            } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
            try assertGone(note("pid"))
            try assertNothingLeft()
        }
    }

    func test_nobodySigningInEndsTheWait() async throws {
        try script("codex", "while :; do sleep 0.05; done")
        await assertRefused(try await signIn(limit: .seconds(2)).signIn(to: .codex, email: nil), "The sign-in timed out. Try again.")
        try assertGone(note("pid"))
        try assertNothingLeft()
    }

    // MARK: Leftovers

    func test_whatACrashLeftIsClearedByTheNextLaunchAndTheNextSignIn() async throws {
        try script("claude", "ls -A \"$CLAUDE_CONFIG_DIR\" > \"$NOTES/found\"\n" + Self.claudeSignsIn)
        for clearsByLaunch in [true, false] {
            let orphan = Process()
            orphan.executableURL = URL(fileURLWithPath: "/bin/sleep")
            orphan.arguments = ["60"]
            try orphan.run()
            defer { orphan.terminate() }
            // The real list, so that the start time it gives is seen to survive being written down.
            var signIn = signIn()
            signIn.processes = LiveProcessList()
            let folder = signIn.folder(.claudeCode)
            try write(Data("{}".utf8), to: folder.appendingPathComponent(".claude.json"))
            try write(Data("old".utf8), to: notes.appendingPathComponent(CommandLineSignIn.claudeService(folder)))
            try signIn.record(orphan.processIdentifier, for: .claudeCode)

            if clearsByLaunch {
                await signIn.clearLeftovers()
                try assertNothingLeft()
            } else {
                let found = try await signIn.signIn(to: .claudeCode, email: nil)
                XCTAssertEqual(ClaudeCodeLogin.parts(of: found.payload)?.refreshToken, "rt")
                XCTAssertEqual(note("found"), "", "it started in an empty folder")
            }
            for _ in 0..<200 where orphan.isRunning { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(orphan.isRunning, "the program of the last run is ended")
        }
    }

    /// The number of a program that has ended can belong to anyone.
    func test_aProgramThatOnlyHasTheSameNumberIsLeftAlone() async throws {
        let other = Process()
        other.executableURL = URL(fileURLWithPath: "/bin/sleep")
        other.arguments = ["60"]
        try other.run()
        defer { other.terminate() }
        let signIn = signIn()
        processes.set([.fake(other.processIdentifier, "/x/codex", started: Date(timeIntervalSince1970: 100))])
        try FileManager.default.createDirectory(at: signIn.folder(.codex), withIntermediateDirectories: true)
        try signIn.record(other.processIdentifier, for: .codex)
        processes.set([.fake(other.processIdentifier, "/bin/sleep", started: Date(timeIntervalSince1970: 200))])

        await signIn.clearLeftovers()

        try assertNothingLeft()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(other.isRunning)
    }

    func test_aKeychainItemThatStaysKeepsTheFolderForTheNextTry() async throws {
        struct StuckItem: LoginItem {
            func read() throws -> Data? { nil }
            func write(_ data: Data) throws {}
            func delete() throws { throw SeatError("The Keychain is locked.") }
            func modifiedAt() throws -> Date? { nil }
            func serviceHasItem() throws -> Bool { true }
        }
        try script("claude", Self.claudeSignsIn)
        var stuck = signIn()
        stuck.item = { _ in StuckItem() }
        try FileManager.default.createDirectory(at: stuck.folder(.claudeCode), withIntermediateDirectories: true)
        await stuck.clearLeftovers()
        XCTAssertTrue(FileManager.default.fileExists(atPath: stuck.folder(.claudeCode).path))
        // An old sign-in found there could be ended by the new one, or taken for it.
        await assertRefused(try await stuck.signIn(to: .claudeCode, email: nil), "couldn't create")
        XCTAssertEqual(note("arguments"), "", "nothing was started")
    }

    // MARK: Finding the program

    func test_theLoginShellIsAskedWhenTheUsualPlacesHaveNone() async throws {
        let elsewhere = home.url.appendingPathComponent("else where", isDirectory: true)
        let claude = try script("claude", Self.claudeSignsIn, in: elsewhere)
        // Startup files can print anything around the answer.
        let shell = try script("shell", "echo Welcome; echo /bin/none; echo '\(claude.path)'; echo bye")
        _ = try await signIn(shell: shell).signIn(to: .claudeCode, email: nil)
        XCTAssertEqual(note("arguments"), "auth\nlogin\n--claudeai")

        let found = try await signIn(shell: shell).finder.find(.claudeCode)
        XCTAssertEqual(found?.path, claude.path)
        XCTAssertEqual(note("arguments"), "-l\n-i\n-c\ncommand -v claude")
    }

    func test_aMissingProgramIsNamed() async throws {
        let shell = try script("shell", "exit 1")
        await assertRefused(try await signIn(shell: shell).signIn(to: .claudeCode, email: nil), "To sign in, install the claude command-line tool.")
        await assertRefused(try await signIn().signIn(to: .codex, email: nil), "To sign in, install the codex command-line tool.")
        try assertNothingLeft()
    }

    func test_aShellThatHangsIsNotWaitedFor() async throws {
        let shell = try script("shell", "while :; do sleep 0.05; done")
        var finder = signIn(shell: shell).finder
        // Long enough for a busy Mac to start the shell and note its pid.
        finder.limit = .seconds(2)
        let found = try await finder.find(.codex)
        XCTAssertNil(found)
        try assertGone(note("pid"))
    }

    /// The name Claude Code gives the item, as `claude auth status` confirmed it: the first 8 hex digits of the
    /// digest of the folder as the variable spells it.
    func test_theKeychainServiceOfAFolder() {
        XCTAssertEqual(
            CommandLineSignIn.claudeService(URL(fileURLWithPath: "/Users/example/Library/Application Support/x/SignIn/claudeCode")),
            "Claude Code-credentials-" + String(sha256Hex(Data("/Users/example/Library/Application Support/x/SignIn/claudeCode".utf8)).prefix(8)))
    }
}

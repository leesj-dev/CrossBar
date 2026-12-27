import Foundation

/// Runs `claude auth login` or `codex login` with an empty settings folder. The program opens the browser itself
/// and waits for it, needs no terminal, and finds no earlier sign-in, which it would end on the server.
///
/// The folder is always at the same path, so that a run that was cut short can be cleared: it also names the
/// Keychain item Claude Code writes.
struct CommandLineSignIn: BrowserSignIn {
    /// A private folder of this copy of CrossBar.
    let root: URL
    var finder: ProgramFinder
    /// All the program gets besides its folder. Nothing is inherited: a `CLAUDE_…` or `OPENAI_…` variable of the
    /// user's shell could send the sign-in elsewhere.
    let environment: [String: String]
    /// The Keychain item of a service, for Claude Code's account name.
    var item: @Sendable (_ service: String) -> any LoginItem
    var processes: any ProcessList
    var limit: Duration = .seconds(600)
    /// How long a program gets to end by itself.
    var grace: Duration = .seconds(2)

    func folder(_ app: SeatApp) -> URL { root.appendingPathComponent(app.rawValue, isDirectory: true) }

    /// Claude Code adds the digest of `CLAUDE_CONFIG_DIR`, exactly as it is spelled, to its usual service.
    static func claudeService(_ folder: URL) -> String { "Claude Code-credentials-\(sha256Hex(Data(path(folder).utf8)).prefix(8))" }

    /// One spelling for the variable and the digest: a home folder's name can have accents in two forms.
    private static func path(_ folder: URL) -> String { folder.path.precomposedStringWithCanonicalMapping }

    // MARK: Signing in

    func signIn(to app: SeatApp, email: String?) async throws -> NewSignIn {
        guard let program = try await finder.find(app) else {
            throw SeatError("To sign in, install the \(ProgramFinder.name(app)) command-line tool.")
        }
        do {
            try await clear(app)
            try makeFolder(app)
        } catch {
            throw SeatError("CrossBar couldn't create a temporary folder for signing in.")
        }
        let result: Result<NewSignIn, any Error>
        do {
            result = .success(try await run(program, app, email))
        } catch {
            result = .failure(error)
        }
        // What can't be cleared now is cleared before the next one.
        try? await clear(app)
        return try result.get()
    }

    private func run(_ program: URL, _ app: SeatApp, _ email: String?) async throws -> NewSignIn {
        let folder = folder(app)
        var environment = environment
        environment[app == .codex ? "CODEX_HOME" : "CLAUDE_CONFIG_DIR"] = Self.path(folder)
        // Programs installed with a package manager can start another one beside them.
        environment["PATH", default: ""] += ":" + program.deletingLastPathComponent().path
        let status = try await runProgram(
            program, app == .codex ? ["login"] : ["auth", "login", "--claudeai"] + Self.address(email),
            environment: environment, folder: folder, limit: limit, grace: grace
        ) { try? record($0, for: app) }
        guard let status else { throw SeatError("The sign-in timed out. Try again.") }
        guard status == 0 else { throw SeatError("The sign-in wasn't completed. Try again.") }
        guard let signIn = try signIn(of: app) else { throw SeatError("The new sign-in couldn't be read. Try again.") }
        return signIn
    }

    /// Fills the address in on Anthropic's page.
    private static func address(_ email: String?) -> [String] {
        guard let email, email.wholeMatch(of: /[^\s@-][^\s@]*@[^\s@]+/) != nil else { return [] }
        return ["--email", email]
    }

    /// The sign-in the program has written. Nil unless it names one account and can be renewed.
    private func signIn(of app: SeatApp) throws -> NewSignIn? {
        let folder = folder(app)
        if app == .codex {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("auth.json")), let auth = try? CodexAuth.parse(data),
                  let identity = auth.identity, auth.refreshToken != nil else { return nil }
            return NewSignIn(app: app, identity: identity, payload: data, email: auth.email)
        }
        guard let bytes = try item(Self.claudeService(folder)).read(),
              let oauth = object(bytes)?["claudeAiOauth"] as? [String: Any],
              let config = try? Data(contentsOf: folder.appendingPathComponent(".claude.json")) else { return nil }
        let login = ClaudeCodeLogin(oauth: oauth, account: object(config)?["oauthAccount"] as? [String: Any])
        guard let identity = login.identity, login.refreshToken != nil, login.namesOneAccount else { return nil }
        return NewSignIn(app: app, identity: identity, payload: try login.payload(), email: login.email)
    }

    private func object(_ data: Data) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] }

    // MARK: Clearing

    func clearLeftovers() async {
        for app in SeatApp.allCases where app.signsInWithBrowser {
            // The folder goes last, so without one there is nothing to clear.
            if FileManager.default.fileExists(atPath: folder(app).path) { try? await clear(app) }
        }
    }

    private func clear(_ app: SeatApp) async throws {
        await endRecorded(app)
        let folder = folder(app)
        if app == .claudeCode { try item(Self.claudeService(folder)).delete() }
        for url in [recordFile(app), folder] {
            do { try FileManager.default.removeItem(at: url) } catch CocoaError.fileNoSuchFile {}
        }
    }

    private func makeFolder(_ app: SeatApp) throws {
        let (files, onlyMe) = (FileManager.default, [FileAttributeKey.posixPermissions: 0o700])
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: onlyMe)
        // A link would lead the sign-in out of the private folder.
        guard try files.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType == .typeDirectory else {
            throw CocoaError(.fileWriteUnknown)
        }
        try files.setAttributes(onlyMe, ofItemAtPath: root.path)
        try files.createDirectory(at: folder(app), withIntermediateDirectories: false, attributes: onlyMe)
    }

    /// Which program is waiting for the browser. If CrossBar ends without ending it, it goes on, and `codex login`
    /// would hold the port the next one needs.
    private struct Record: Codable {
        var pid: Int32
        var started: Date
    }

    private func recordFile(_ app: SeatApp) -> URL { root.appendingPathComponent("\(app.rawValue).json") }

    func record(_ pid: Int32, for app: SeatApp) throws {
        guard let started = try processes.all().first(where: { $0.pid == pid })?.started else { return }
        try JSONEncoder().encode(Record(pid: pid, started: started)).write(to: recordFile(app))
    }

    private func endRecorded(_ app: SeatApp) async {
        func isRunning(_ record: Record) -> Bool {
            // Its number can belong to another program by now, which has another start time.
            (try? processes.all())?.contains {
                $0.pid == record.pid && abs(($0.started ?? .distantPast).timeIntervalSince(record.started)) < 0.01
            } == true
        }
        guard let record = (try? Data(contentsOf: recordFile(app))).flatMap({ try? JSONDecoder().decode(Record.self, from: $0) }),
              record.pid > 1, isRunning(record) else { return }
        kill(record.pid, SIGTERM)
        try? await Task.sleep(for: grace)
        if isRunning(record) { kill(record.pid, SIGKILL) }
    }
}

/// Finds the command line program of Claude Code or Codex.
struct ProgramFinder: Sendable {
    /// Where Codex's desktop app is, which brings the program with it.
    var codexApps: @Sendable () -> [URL]
    var folders: [URL]
    /// The user's login shell, which knows the places its startup files add.
    var shell: URL?
    var environment: [String: String]
    var limit: Duration = .seconds(10)

    static func name(_ app: SeatApp) -> String { app == .codex ? "codex" : "claude" }

    static func folders(home: URL) -> [URL] {
        [home.appendingPathComponent(".local/bin"), URL(fileURLWithPath: "/opt/homebrew/bin"),
         URL(fileURLWithPath: "/usr/local/bin"), home.appendingPathComponent(".claude/local")]
    }

    func find(_ app: SeatApp) async throws -> URL? {
        let name = Self.name(app)
        // The desktop app's name for its program now, and its older one.
        let bundled = app != .codex ? [] : codexApps().flatMap { bundle in
            ["codex-cli/CodexCLI.app/Contents/MacOS/codex", "codex"].map { bundle.appendingPathComponent("Contents/Resources/\($0)") }
        }
        let known = (bundled + folders.map { $0.appendingPathComponent(name) }).first(where: Self.isProgram)
        if let known { return known }
        return try await askShell(name)
    }

    private static func isProgram(_ url: URL) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) && !isFolder.boolValue
            && FileManager.default.isExecutableFile(atPath: url.path)
    }

    private func askShell(_ name: String) async throws -> URL? {
        guard let shell else { return nil }
        // A file rather than a pipe: something the startup files leave running would keep a pipe open.
        let answer = FileManager.default.temporaryDirectory.appendingPathComponent("crossbar-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: answer.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              let output = try? FileHandle(forWritingTo: answer) else { return nil }
        defer {
            try? output.close()
            try? FileManager.default.removeItem(at: answer)
        }
        // Interactive as well, because many add to PATH only in `.zshrc`.
        guard try await runProgram(
            shell, ["-l", "-i", "-c", "command -v \(name)"], environment: environment, output: output, limit: limit,
            grace: .milliseconds(200)) != nil else { return nil }
        // Startup files can print lines of their own.
        return (try? String(contentsOf: answer, encoding: .utf8))?.split(separator: "\n")
            .map(String.init).last { $0.hasPrefix("/") && $0.hasSuffix("/\(name)") && Self.isProgram(URL(fileURLWithPath: $0)) }
            .map { URL(fileURLWithPath: $0) }
    }
}

/// Runs a program without a terminal and returns its exit status, or nil when it took longer than `limit`. A
/// program that is given up on, also because the task was cancelled, has ended when this returns. What it prints
/// is thrown away unless `output` takes it.
package func runProgram(
    _ program: URL, _ arguments: [String], environment: [String: String], folder: URL? = nil,
    output: FileHandle = .nullDevice, limit: Duration, grace: Duration, started: (Int32) -> Void = { _ in }
) async throws -> Int32? {
    try Task.checkCancellation()
    let process = Process()
    process.executableURL = program
    process.arguments = arguments
    process.environment = environment
    process.currentDirectoryURL = folder
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    let (ends, end) = AsyncStream.makeStream(of: Int32?.self)
    process.terminationHandler = { end.yield($0.terminationStatus) }
    do {
        try process.run()
    } catch {
        throw SeatError("CrossBar couldn't run \(program.lastPathComponent).")
    }
    started(process.processIdentifier)
    let timer = Task {
        try await Task.sleep(for: limit)
        end.yield(nil)
    }
    defer { timer.cancel() }
    // Nil without a value when the task is cancelled.
    if case .some(.some(let status)) = await ends.first(where: { _ in true }) {
        try Task.checkCancellation()
        return status
    }
    let pid = process.processIdentifier
    // Its own task, because sleeping ends at once in a cancelled one.
    await Task {
        process.terminate()
        let deadline = ContinuousClock.now + grace
        while process.isRunning {
            // `Process` gives each program a group of its own, so this ends what it started too.
            if ContinuousClock.now >= deadline { kill(-pid, SIGKILL) }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }.value
    try Task.checkCancellation()
    return nil
}

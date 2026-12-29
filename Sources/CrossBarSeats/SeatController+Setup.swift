import CrossBarSystem
import Foundation

extension SeatController {
    /// The controller of this Mac's real sign-ins. Only the app makes one: macOS lets no other program open
    /// the saved copies. It stops a test that reaches it, because a test must never see a real sign-in; use
    /// `isolated` there. `codexCheck` is the only thing here that uses the network.
    public static func live(codexCheck: @escaping SignInCheck) -> SeatController {
        requireRealUse()
        let home = FileManager.default.homeDirectoryForCurrentUser
        let environment = ProcessInfo.processInfo.environment
        let claude = ClaudeCodePaths(home: home, environment: environment, userName: NSUserName())
        return make(
            home: home, claude: claude, browser: CommandLineSignIn.live(home: home, account: claude.account),
            parts: Parts(
                claudeItem: SecurityCommandItem(app: .claudeCode, service: claude.service, account: claude.account),
                antigravityItem: AntigravityItem(
                    flag: AntigravitySeat.Paths(home: home).unifiedFlag,
                    unified: SecurityCommandItem(
                        app: .antigravity, service: AntigravitySeat.service, account: AntigravitySeat.unifiedAccount),
                    plain: SecurityCommandItem(
                        app: .antigravity, service: AntigravitySeat.service, account: AntigravitySeat.plainAccount)),
                claudeApp: RunningAppControl.claude, codexApp: RunningAppControl.codex,
                antigravityApp: RunningAppControl.antigravity, processes: LiveProcessList(),
                files: FileSignInStore(root: savedFolder(home)),
                keychain: KeychainSignInStore(items: KeychainItems(service: KeychainSignInStore.service)),
                codexCheck: codexCheck))
    }

    /// A controller that lives in `home`, a temporary folder, and holds its copies in memory. It reads no
    /// Keychain item, sees no process and opens no app.
    public static func isolated(home: URL) -> SeatController {
        precondition(
            home.standardizedFileURL.path != FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path,
            "An isolated controller needs a home folder of its own.")
        let store = MemorySignInStore()
        return make(
            home: home, claude: ClaudeCodePaths(home: home, environment: [:], userName: "isolated"),
            parts: Parts(
                claudeItem: MemoryLoginItem(), antigravityItem: MemoryLoginItem(), claudeApp: NoApp(),
                codexApp: NoApp(), antigravityApp: NoApp(), processes: NoProcesses(), files: store, keychain: store,
                codexCheck: { _, _ in false }))
    }

    private struct Parts {
        var claudeItem: any LoginItem
        var antigravityItem: any LoginItem
        var claudeApp: any ManagedApp
        var codexApp: any ManagedApp
        var antigravityApp: any ManagedApp
        var processes: any ProcessList
        var files: any SavedSignInStore
        var keychain: any SavedSignInStore
        var codexCheck: SignInCheck
    }

    private static func make(
        home: URL, claude: ClaudeCodePaths, browser: any BrowserSignIn = NoBrowserSignIn(), parts: Parts
    ) -> SeatController {
        let now: @Sendable () -> Date = { Date() }
        let journal = ChangeJournal(beside: lockFile(home))
        let sessions = ClaudeCodeSessions(
            folder: claude.folder.appendingPathComponent("sessions", isDirectory: true), processes: parts.processes)
        let activity = ClaudeTranscripts(folder: claude.folder.appendingPathComponent("projects", isDirectory: true), now: now)
        return SeatController(
            adapters: [
                ClaudeAppSeat(
                    paths: ClaudeAppPaths(home: home), desktop: parts.claudeApp, processes: parts.processes,
                    sessions: sessions, activity: activity, store: parts.files, journal: journal, timing: AppTiming(), now: now),
                ClaudeCodeSeat(
                    paths: claude, item: parts.claudeItem, sessions: sessions, activity: activity,
                    store: parts.keychain, journal: journal, now: now),
                CodexSeat(
                    folder: home.appendingPathComponent(".codex", isDirectory: true), desktop: parts.codexApp,
                    processes: parts.processes, store: parts.keychain, journal: journal, check: parts.codexCheck,
                    timing: AppTiming(), now: now),
                AntigravitySeat(
                    paths: .init(home: home), item: parts.antigravityItem, desktop: parts.antigravityApp,
                    processes: parts.processes, store: parts.keychain, journal: journal, timing: AppTiming(), now: now)
            ],
            browser: browser, lockFile: lockFile(home))
    }

    /// The folder and the lock file earlier versions use, so they and this one never write at once.
    static func savedFolder(_ home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/CrossBar/SignIns", isDirectory: true)
    }

    static func lockFile(_ home: URL) -> URL { savedFolder(home).appendingPathComponent(".lock") }

    static func requireRealUse() {
        precondition(NSClassFromString("XCTestCase") == nil, "Tests must not reach this Mac's real sign-ins.")
    }
}

extension CommandLineSignIn {
    /// Opens this Mac's real browser and writes a real Keychain item for as long as a sign-in takes, so only the
    /// app may make one.
    static func live(home: URL, account: String) -> CommandLineSignIn {
        SeatController.requireRealUse()
        let user = ProcessInfo.processInfo.environment["USER"].flatMap { $0.isEmpty ? nil : $0 } ?? NSUserName()
        let environment = [
            "HOME": home.path, "USER": user, "LOGNAME": user, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TMPDIR": NSTemporaryDirectory(), "LANG": "en_US.UTF-8"
        ]
        return CommandLineSignIn(
            // The development and the released app each have a folder, and so a Keychain item, of their own.
            root: URL.applicationSupportDirectory
                .appendingPathComponent(Bundle.main.bundleIdentifier ?? developmentBundleIdentifier, isDirectory: true)
                .appendingPathComponent("SignIn", isDirectory: true),
            finder: ProgramFinder(
                codexApps: { RunningAppControl.codex.locations() }, folders: ProgramFinder.folders(home: home),
                shell: getpwuid(getuid()).flatMap { $0.pointee.pw_shell }.map { URL(fileURLWithPath: String(cString: $0)) },
                environment: environment),
            environment: environment,
            item: { SecurityCommandItem(app: .claudeCode, service: $0, account: account) }, processes: LiveProcessList())
    }
}

extension SignInMigration {
    /// Moves this Mac's copies. Like `SeatController.live`, only the app may run it.
    public static func live() -> SignInMigration {
        SeatController.requireRealUse()
        let home = FileManager.default.homeDirectoryForCurrentUser
        return SignInMigration(
            files: FileSignInStore(root: SeatController.savedFolder(home)),
            store: KeychainSignInStore(items: KeychainItems(service: KeychainSignInStore.service)),
            lockFile: SeatController.lockFile(home))
    }
}

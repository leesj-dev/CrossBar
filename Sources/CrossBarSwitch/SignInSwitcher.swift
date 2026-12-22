import Foundation

/// The one entry point for reading and switching which account Claude Code, the Claude app and Codex are
/// signed in to on this Mac. The app's menu and `crossbar switch` both go through it, and one switch runs
/// at a time across every process.
///
/// Accounts are named as CrossBar's own accounts name them: `accountUuid/organizationUuid` for Claude and
/// `chatgpt_account_id/email` for ChatGPT. CrossBar saves each sign-in it sees, and the sign-in a switch
/// replaces, so it can put any account back that was signed in on this Mac before. It never signs in on
/// its own: an account that was never signed in here has nothing saved to switch to.
public final class SignInSwitcher: Sendable {
    let claude: ClaudeCodeSignIn
    let desktop: ClaudeDesktopSignIn
    let codex: CodexSignIn
    let store: SavedSignIns
    let lockFile: URL
    let now: @Sendable () -> Date

    init(
        claude: ClaudeCodeSignIn, desktop: ClaudeDesktopSignIn, codex: CodexSignIn, root: URL,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.claude = claude
        self.desktop = desktop
        self.codex = codex
        store = SavedSignIns(root: root)
        lockFile = root.appendingPathComponent(".lock")
        self.now = now
    }

    public static func standard(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> SignInSwitcher {
        let claudePaths = ClaudeCodePaths.standard(environment: environment, home: home, userName: NSUserName())
        return SignInSwitcher(
            claude: ClaudeCodeSignIn(
                paths: claudePaths,
                keychain: SecurityCommandKeychain(service: claudePaths.service, account: claudePaths.account)),
            desktop: ClaudeDesktopSignIn(paths: .standard(home: home), app: ClaudeDesktopSignIn.claudeApp),
            codex: CodexSignIn(
                paths: CodexPaths.standard(environment: environment, home: home),
                desktop: RunningAppControl.codexDesktop,
                // `ps` blocks, so it runs off the caller's actor.
                cliCount: { await Task.detached { CodexProcesses.liveInteractiveCLICount() }.value }),
            root: home.appendingPathComponent("Library/Application Support/CrossBar/SignIns", isDirectory: true))
    }

    // MARK: Reading

    /// Who is signed in now, and which accounts have a saved sign-in. It also saves the current sign-in, so
    /// renewed tokens are kept and the account can be switched back to later; while another process is
    /// switching it only reads.
    public func status(_ app: SignInApp) -> SignInStatus {
        if app == .claudeDesktop { forgetEndedDesktopSessions() }
        var saved = store.identities(app)
        do {
            guard let current = try currentSignIn(app) else { return SignInStatus(current: nil, saved: saved) }
            guard let identity = current.identity else {
                return SignInStatus(current: nil, saved: saved, problem: noIdentity(app))
            }
            if let payload = current.payload, let lock = try? SwitchLock.acquire(lockFile) {
                if (try? store.save(app, identity: identity, payload: payload, now: now())) != nil {
                    saved.insert(identity)
                }
                withExtendedLifetime(lock) {}
            }
            return SignInStatus(current: identity, saved: saved)
        } catch {
            return SignInStatus(current: nil, saved: saved, problem: error.localizedDescription)
        }
    }

    // MARK: Switching

    /// Signs every app of `kind` that CrossBar holds a saved sign-in for in as `identity`, first saving each
    /// sign-in it replaces. An app with nothing saved for the account keeps its sign-in. A failure stops the
    /// switch; apps already switched stay switched, and the error names them.
    public func switchAccount(_ kind: SignInKind, identity: String) async throws -> SwitchOutcome {
        guard let lock = try SwitchLock.acquire(lockFile) else {
            throw SwitchError("Another switch is running on this Mac. Wait for it to finish.")
        }
        defer { withExtendedLifetime(lock) {} }
        let targets = kind.apps.compactMap { app in store.load(app, identity: identity).map { (app, $0) } }
        guard !targets.isEmpty else {
            throw SwitchError("CrossBar has no saved sign-in for this account. Sign in to it once in \(kind.signInPlaces) on this Mac.")
        }
        var switched: [SignInApp] = []
        for (app, target) in targets {
            do {
                let outcome = switch app {
                case .claude: try switchClaude(to: target)
                case .claudeDesktop: try await switchDesktop(to: target)
                case .codex: try await switchCodex(to: target)
                }
                guard outcome == .switched else { continue }
                switched.append(app)
                try? store.markUsed(app, identity: identity, at: now())
            } catch {
                guard let first = switched.first else { throw error }
                throw SwitchError("\(first.displayName) switched to this account, but \(app.displayName) did not. \(error.localizedDescription)")
            }
        }
        return switched.isEmpty ? .alreadyActive : .switched
    }

    private func switchClaude(to target: SavedSignIn) throws -> SwitchOutcome {
        guard claude.identity(ofPayload: target.payload) == target.identity else { throw damaged(.claude) }
        let current = try claude.current()
        if let current {
            guard let identity = current.identity else { throw SwitchError(noIdentity(.claude) + " Nothing was changed.") }
            // Keeps the tokens Claude Code renewed since the last save.
            if current.hasRefreshToken {
                try store.save(.claude, identity: identity, payload: claude.payload(of: current), now: now())
            }
            if identity == target.identity { return .alreadyActive }
        }
        try claude.apply(target.payload, over: current)
        guard (try? claude.current())?.identity == target.identity else {
            if let current { try? claude.apply(claude.payload(of: current), over: try? claude.current()) }
            throw SwitchError("Claude Code's Keychain item did not take the new sign-in. The previous one was put back.")
        }
        return .switched
    }

    private func switchDesktop(to target: SavedSignIn) async throws -> SwitchOutcome {
        guard let login = desktop.login(fromPayload: target.payload), login.isComplete,
              let accountID = login.accountID, target.identity.hasPrefix(accountID + "/") else { throw damaged(.claudeDesktop) }
        if let current = try currentDesktop(), current.identity == target.identity {
            // Keeps the tokens the app renewed since the last save.
            if current.login.isComplete {
                try store.save(.claudeDesktop, identity: target.identity, payload: desktop.payload(of: current.login), now: now())
            }
            return .alreadyActive
        }
        let wasRunning = try await replaceDesktopLogin { _ in login }
        // A closed app loads the new sign-in when it is next opened.
        guard wasRunning else { return .switched }
        do {
            try await desktop.reopen(expecting: target.identity)
        } catch is ClaudeDesktopSignIn.SessionEnded {
            try? store.forget(.claudeDesktop, identity: target.identity)
            throw SwitchError(sessionEnded)
        }
        return .switched
    }

    /// Whether the Claude app is on this Mac and still has to be signed in to `identity` once before it can
    /// be switched to it.
    public func claudeAppNeedsSignIn(to identity: String) -> Bool {
        guard FileManager.default.fileExists(atPath: desktop.paths.config.path) else { return false }
        let status = status(.claudeDesktop)
        return status.current != identity && !status.saved.contains(identity)
    }

    /// Opens the Claude app on its sign-in screen, so another account can sign in. A signed-in app is quit
    /// and signed out on this Mac only: the account's session stays alive on the server, unlike with the
    /// app's own Log Out, so its saved sign-in keeps working.
    public func openClaudeAppSignIn() async throws {
        guard let lock = try SwitchLock.acquire(lockFile) else {
            throw SwitchError("Another switch is running on this Mac. Wait for it to finish.")
        }
        defer { withExtendedLifetime(lock) {} }
        let login = try ClaudeDesktopFiles.read(desktop.paths)
        if login.hasTokens || login.hasSessionKey {
            _ = try await replaceDesktopLogin { previous in
                // An incomplete sign-in isn't saved, so clearing it would lose the account.
                guard previous.isComplete else {
                    throw SwitchError("The Claude app isn't fully signed in, so there is no sign-in to keep. Nothing was changed.")
                }
                return ClaudeDesktopLogin(config: [:], cookieSchema: previous.cookieSchema, cookies: [])
            }
        }
        do {
            try await desktop.app.open()
        } catch {
            throw SwitchError("The Claude app is signed out, but it did not open. Open it from Applications and sign in.")
        }
    }

    /// Quits the Claude app, saves its sign-in and writes the one `replacement` makes from it. Returns
    /// whether the app was running; it is left closed, or reopened as it was when something fails.
    private func replaceDesktopLogin(
        _ replacement: (ClaudeDesktopLogin) throws -> ClaudeDesktopLogin
    ) async throws -> Bool {
        let wasRunning = try await desktop.quit()
        do {
            // Read after quitting: the app may have renewed its tokens on the way out.
            let previous = try ClaudeDesktopFiles.read(desktop.paths)
            let login = try replacement(previous)
            if previous.hasTokens {
                guard let identity = try currentDesktop()?.identity else {
                    throw SwitchError(noIdentity(.claudeDesktop) + " Nothing was changed.")
                }
                if previous.isComplete {
                    try store.save(.claudeDesktop, identity: identity, payload: desktop.payload(of: previous), now: now())
                }
            }
            try ClaudeDesktopFiles.write(login, previous: previous, desktop.paths)
        } catch {
            if wasRunning { try? await desktop.app.open() }
            throw error
        }
        return wasRunning
    }

    private var sessionEnded: String {
        "This account's session in the Claude app has ended, for example by Log Out, so the app opened signed out and CrossBar forgot its copy. Sign in to the account in the Claude app again."
    }

    /// Log Out in the Claude app ends the account's session on the server, so a copy saved before it can
    /// only open the app signed out. Such copies are deleted, and Switch is no longer offered for them.
    private func forgetEndedDesktopSessions() {
        let ended = ClaudeDesktopLog.endedSessions(log: desktop.paths.log)
        guard !ended.isEmpty, let lock = try? SwitchLock.acquire(lockFile) else { return }
        defer { withExtendedLifetime(lock) {} }
        for (identity, endedAt) in ended {
            guard let copy = store.load(.claudeDesktop, identity: identity),
                  (copy.capturedAt ?? copy.savedAt) <= endedAt else { continue }
            try? store.forget(.claudeDesktop, identity: identity)
        }
    }

    private func switchCodex(to target: SavedSignIn) async throws -> SwitchOutcome {
        let auth = try CodexAuth.parse(target.payload)
        guard auth.identity == target.identity else { throw damaged(.codex) }
        if let current = try codex.current(), current.identity == target.identity {
            try store.save(.codex, identity: target.identity, payload: current.raw, now: now())
            return .alreadyActive
        }
        try await codex.refuseWhileCLIRuns()
        let wasRunning = try await codex.quitDesktop()
        do {
            // Read after quitting: the desktop app may have renewed its tokens on the way out.
            let previous = try codex.current()
            if let previous {
                guard let identity = previous.identity else { throw SwitchError(noIdentity(.codex) + " Nothing was changed.") }
                try store.save(.codex, identity: identity, payload: previous.raw, now: now())
            }
            try codex.write(auth, previous: previous)
        } catch {
            if wasRunning { try? await codex.desktop.open() }
            throw error
        }
        // The new sign-in is in place either way; a desktop app that doesn't reopen is opened by hand.
        if wasRunning { try? await codex.desktop.open() }
        return .switched
    }

    // MARK: Helpers

    private struct Current {
        var identity: String?
        /// What a saved copy holds; nil when the sign-in can't renew itself and isn't worth keeping.
        var payload: Data?
    }

    private func currentDesktop() throws -> ClaudeDesktopSignIn.Current? {
        try desktop.current { login in
            store.all(.claudeDesktop).first { desktop.login(fromPayload: $0.payload)?.isSameSession(as: login) == true }?.identity
        }
    }

    private func currentSignIn(_ app: SignInApp) throws -> Current? {
        switch app {
        case .claude:
            guard let login = try claude.current() else { return nil }
            return Current(identity: login.identity, payload: login.hasRefreshToken ? try claude.payload(of: login) : nil)
        case .claudeDesktop:
            guard let current = try currentDesktop() else { return nil }
            let payload = current.identity != nil && current.login.isComplete ? try desktop.payload(of: current.login) : nil
            return Current(identity: current.identity, payload: payload)
        case .codex:
            guard let auth = try codex.current() else { return nil }
            return Current(identity: auth.identity, payload: auth.raw)
        }
    }

    private func noIdentity(_ app: SignInApp) -> String {
        switch app {
        case .claude: "Claude Code's sign-in doesn't name its account. Run /login in Claude Code once."
        case .claudeDesktop: "The Claude app hasn't logged which account it loaded yet. Open it and wait for it to load."
        case .codex: "Codex is signed in with an API key, which names no ChatGPT account."
        }
    }

    private func damaged(_ app: SignInApp) -> SwitchError {
        SwitchError("CrossBar's saved \(app.displayName) sign-in for this account is damaged. Sign in to it in \(app.displayName) again.")
    }
}

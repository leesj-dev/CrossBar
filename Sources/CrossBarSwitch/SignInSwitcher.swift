import Foundation

/// The one entry point for reading and switching which account Claude Code and Codex are signed in to on
/// this Mac. The app's menu and `crossbar switch` both go through it, and one switch runs at a time across
/// every process.
///
/// Accounts are named as CrossBar's own accounts name them: `accountUuid/organizationUuid` for Claude and
/// `chatgpt_account_id/email` for ChatGPT. CrossBar saves each sign-in it sees, and the sign-in a switch
/// replaces, so it can put any account back that was signed in on this Mac before. It never signs in on
/// its own: an account that was never signed in here has nothing saved to switch to.
public final class SignInSwitcher: Sendable {
    let claude: ClaudeCodeSignIn
    let codex: CodexSignIn
    let store: SavedSignIns
    let lockFile: URL
    let now: @Sendable () -> Date

    init(claude: ClaudeCodeSignIn, codex: CodexSignIn, root: URL, now: @escaping @Sendable () -> Date = Date.init) {
        self.claude = claude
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

    /// Signs `app` in as `identity` from its saved sign-in, first saving the sign-in it replaces.
    public func switchTo(_ app: SignInApp, identity: String) async throws -> SwitchOutcome {
        guard let lock = try SwitchLock.acquire(lockFile) else {
            throw SwitchError("Another switch is running on this Mac. Wait for it to finish.")
        }
        defer { withExtendedLifetime(lock) {} }
        guard let target = store.load(app, identity: identity) else {
            throw SwitchError("CrossBar has no saved \(app.displayName) sign-in for this account. Sign in to it once in \(app.displayName) on this Mac.")
        }
        let outcome = switch app {
        case .claude: try switchClaude(to: target)
        case .codex: try await switchCodex(to: target)
        }
        if outcome == .switched { try? store.markUsed(app, identity: identity, at: now()) }
        return outcome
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

    private func currentSignIn(_ app: SignInApp) throws -> Current? {
        switch app {
        case .claude:
            guard let login = try claude.current() else { return nil }
            return Current(identity: login.identity, payload: login.hasRefreshToken ? try claude.payload(of: login) : nil)
        case .codex:
            guard let auth = try codex.current() else { return nil }
            return Current(identity: auth.identity, payload: auth.raw)
        }
    }

    private func noIdentity(_ app: SignInApp) -> String {
        switch app {
        case .claude: "Claude Code's sign-in doesn't name its account. Run /login in Claude Code once."
        case .codex: "Codex is signed in with an API key, which names no ChatGPT account."
        }
    }

    private func damaged(_ app: SignInApp) -> SwitchError {
        SwitchError("CrossBar's saved \(app.displayName) sign-in for this account is damaged. Sign in to it in \(app.displayName) again.")
    }
}

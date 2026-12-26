import CrossBarFiles
import Foundation

/// `auth.json` as read from disk. `raw` is kept byte for byte so putting it back never drops fields CrossBar
/// does not know.
struct CodexAuth: Equatable, Sendable {
    let raw: Data
    /// `chatgpt_account_id/email`, as CrossBar names a ChatGPT account. Nil for an API key sign-in, which
    /// names no account.
    let identity: String?
    let refreshToken: String?

    static func parse(_ data: Data) throws -> CodexAuth {
        let unknown = SeatError("Codex's sign-in file is not in a shape CrossBar knows.")
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw unknown }
        let tokens = root["tokens"] as? [String: Any]
        let idToken = tokens?["id_token"] as? String
        // JSON null is not a string, so it does not count as an API key.
        guard idToken != nil || nonEmpty(root["OPENAI_API_KEY"]) != nil else { throw unknown }

        let claims = idToken.map(jwtClaims) ?? [:]
        let auth = claims["https://api.openai.com/auth"] as? [String: Any]
        let accountID = nonEmpty(auth?["chatgpt_account_id"]) ?? nonEmpty(tokens?["account_id"])
        let email = nonEmpty(claims["email"])
        return CodexAuth(
            raw: data, identity: accountID.flatMap { id in email.map { "\(id)/\($0)" } },
            refreshToken: nonEmpty(tokens?["refresh_token"]))
    }
}

/// Codex: `auth.json` in `~/.codex`, which the CLI and the desktop app share. `CODEX_HOME` is not looked at,
/// because the app and a shell would see different folders.
struct CodexSeat: SeatAdapter {
    let app = SeatApp.codex
    /// `~/.codex`
    let folder: URL
    let desktop: any ManagedApp
    let processes: any ProcessList
    let store: any SavedSignInStore
    let journal: ChangeJournal
    let timing: AppTiming
    let now: @Sendable () -> Date

    private var authFile: URL { folder.appendingPathComponent("auth.json") }

    // MARK: Reading

    func inspect() async -> SeatState {
        let running = await !desktop.instances().isEmpty
        var state = SeatState(app: app, presence: .notInstalled, effect: running ? .restartsApp : .immediate)
        do {
            state.ready = try store.ready(app)
            if let auth = try current() {
                if let identity = auth.identity {
                    state.current = [app.key(identity)]
                    state.ready.formUnion(state.current)
                } else {
                    state.problem = Self.noIdentity
                }
            }
        } catch {
            state.problem = reason(error)
        }
        if !state.ready.isEmpty || state.problem != nil {
            state.presence = .inUse
        } else if desktop.isInstalled() || FileManager.default.fileExists(atPath: folder.path) {
            state.presence = .unused
        }
        return state
    }

    func plan(_ account: AccountKey) async -> ChangePlan {
        let state = await inspect()
        var plan = ChangePlan(app: app, account: account, effect: state.effect)
        plan.isCurrent = state.current.contains(account)
        guard !plan.isCurrent else { return plan }
        if let problem = state.problem {
            plan.refusal = problem
        } else if !state.ready.contains(account) {
            plan.refusal = app.noCopy()
        } else {
            plan.refusal = refusal()
        }
        return plan
    }

    private func refusal() -> String? {
        guard !keepsSignInElsewhere() else {
            return "Codex is set to keep its sign-in in the Keychain (cli_auth_credentials_store), which CrossBar can't change."
        }
        do {
            return CodexProcesses(try processes.all()).refusal
        } catch {
            return reason(error) + " Nothing was changed."
        }
    }

    /// With this setting Codex reads the Keychain first, so a new `auth.json` would change nothing.
    private func keepsSignInElsewhere() -> Bool {
        guard let config = try? String(contentsOf: folder.appendingPathComponent("config.toml"), encoding: .utf8),
              let match = config.firstMatch(of: /(?m)^\s*cli_auth_credentials_store\s*=\s*["']([^"']*)["']/) else { return false }
        return match.1 != "file"
    }

    private static let noIdentity = "Codex is signed in with an API key, which names no ChatGPT account."

    /// Nil when Codex is signed out.
    private func current() throws -> CodexAuth? {
        guard FileManager.default.fileExists(atPath: authFile.path) else { return nil }
        guard let data = try? Data(contentsOf: authFile) else {
            throw SeatError("Codex's sign-in file could not be read.")
        }
        return try CodexAuth.parse(data)
    }

    // MARK: Writing

    func capture() async throws {
        guard let auth = try current(), let identity = auth.identity else { return }
        try store.save(app, identity: identity, payload: auth.raw, now: now())
    }

    /// `auth.json` is replaced in one step, so it is one whole sign-in or the other, and it names its account.
    /// Nothing has to be written.
    func recover(_ change: UnfinishedChange) async throws { _ = try current() }

    func change(to account: AccountKey) async throws -> SeatState {
        let before = try current()
        if let identity = before?.identity, app.key(identity) == account {
            try await capture()
            return await inspect()
        }
        guard let copy = try store.load(app, account) else { throw SeatError(app.noCopy()) }
        guard let target = try? CodexAuth.parse(copy.payload), target.identity == copy.identity else { throw app.damagedCopy() }
        // Before quitting anything, so a sign-in that can't be kept doesn't cost the user an app restart.
        try saveOutgoing(before)
        if let refusal = refusal() { throw SeatError(refusal) }

        let closed = try await desktop.quitAll(timing, name: "Codex")
        do {
            try await waitForCodexToEnd()
            // Read after quitting: the desktop app may have renewed its tokens on the way out.
            let previous = try current()
            guard previous?.identity == before?.identity else {
                throw SeatError("Codex's account changed in the meantime. Nothing was changed.")
            }
            try saveOutgoing(previous)
            try journal.begin(app, from: previous?.identity.map(app.key), to: account, now: now())
            try write(target, over: previous)
        } catch {
            await desktop.reopen(closed)
            throw error
        }
        store.markUsed(copy, app, now: now())
        // The new sign-in is in place either way; a desktop app that doesn't reopen is opened by hand.
        await desktop.reopen(closed)
        return await inspect()
    }

    func beginSignIn(_ account: AccountKey) async throws -> SignInStep {
        // A Codex that still runs with the old account could write it back, or spend the token saved here.
        if let refusal = refusal() { throw SeatError(refusal) }
        // Signing in replaces the current sign-in, so it has to be saved now.
        try saveOutgoing(try current())
        return .runCommand(
            instruction: "Close every Codex session and quit the Codex app first. Then run this command in Terminal and sign in to the account. Don't log out: the current account's saved sign-in could stop working.",
            command: "codex login")
    }

    private func saveOutgoing(_ auth: CodexAuth?) throws {
        guard let auth else { return }
        guard let identity = auth.identity else { throw SeatError(Self.noIdentity + " Nothing was changed.") }
        try store.saveOutgoing(app, identity: identity, payload: auth.raw, now: now())
    }

    /// The desktop app's own Codex processes can outlive it for a moment, and a session can have started
    /// while it was quitting. With the app gone, every one that is left counts.
    private func waitForCodexToEnd() async throws {
        let deadline = ContinuousClock.now + timing.quit
        while let refusal = refusal() {
            guard ContinuousClock.now < deadline else { throw SeatError(refusal) }
            try? await Task.sleep(for: timing.poll)
        }
        guard await desktop.instances().isEmpty else {
            throw SeatError("Codex was opened again, so nothing was changed. Try again.")
        }
    }

    /// Writes `target` and reads it back; anything that goes wrong puts `previous` back.
    private func write(_ target: CodexAuth, over previous: CodexAuth?) throws {
        do {
            try replaceAtomically(target.raw, at: authFile, mode: 0o600)
            guard try current() == target else { throw SeatError("Codex's sign-in file did not take the new account.") }
        } catch {
            let back = restore(previous)
            throw SeatError(
                reason(error) + (back ? " The previous sign-in was put back."
                    : " The previous sign-in could not be put back. Sign in to Codex again."),
                leftChanged: !back)
        }
    }

    private func restore(_ previous: CodexAuth?) -> Bool {
        do {
            if case .success(let found) = Result(catching: current), found == previous { return true }
            if let previous {
                try replaceAtomically(previous.raw, at: authFile, mode: 0o600)
            } else {
                try FileManager.default.removeItem(at: authFile)
            }
            return try current() == previous
        } catch {
            return false
        }
    }
}

import CrossBarSystem
import Foundation

/// `auth.json` as read from disk. `raw` is kept byte for byte so putting it back never drops fields CrossBar
/// does not know.
struct CodexAuth: Equatable, Sendable {
    let raw: Data
    /// `chatgpt_account_id/email`, as CrossBar names a ChatGPT account. Nil for an API key sign-in, which
    /// names no account.
    let identity: String?
    let email: String?
    let accountID: String?
    let accessToken: String?
    let refreshToken: String?

    static func parse(_ data: Data) throws -> CodexAuth {
        let unknown = SeatError("Codex's sign-in file is in an unsupported format.")
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw unknown }
        let tokens = root["tokens"] as? [String: Any]
        let idToken = tokens?["id_token"] as? String
        // JSON null is not a string, so it does not count as an API key.
        guard idToken != nil || nonEmpty(root["OPENAI_API_KEY"]) != nil else { throw unknown }

        let claims = idToken.flatMap { jwtPayload($0) } ?? [:]
        let auth = claims["https://api.openai.com/auth"] as? [String: Any]
        let accountID = nonEmpty(auth?["chatgpt_account_id"]) ?? nonEmpty(tokens?["account_id"])
        let email = nonEmpty(claims["email"])
        return CodexAuth(
            raw: data, identity: accountID.flatMap { id in email.map { "\(id)/\($0)" } }, email: email,
            accountID: accountID, accessToken: nonEmpty(tokens?["access_token"]),
            refreshToken: nonEmpty(tokens?["refresh_token"]))
    }
}

/// Asks the server whether it has ended the sign-in an access token belongs to. The second value is the
/// ChatGPT account id. True only for a definite answer: no network or an outage says nothing.
public typealias SignInCheck = @Sendable (_ accessToken: String, _ accountID: String?) async -> Bool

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
    let check: SignInCheck
    let timing: AppTiming
    let now: @Sendable () -> Date

    var replaceAuth: @Sendable (Data, URL, () throws -> Void) throws -> Void = { data, url, check in
        try replaceAppFile(data, at: url, mode: 0o600, beforeRename: check)
    }

    private var authFile: URL { folder.appendingPathComponent("auth.json") }

    // MARK: Reading

    func inspect() async -> SeatState {
        var (state, ended) = await look()
        if state.problem == nil, !state.current.isDisjoint(with: ended) { state.problem = SeatError.endedCopy.message }
        return state
    }

    /// The state without a word about an ended current sign-in, which doesn't stop a change to another account.
    private func look() async -> (state: SeatState, ended: Set<AccountKey>) {
        let running = await !desktop.instances().isEmpty
        var state = SeatState(app: app, presence: .notInstalled, effect: running ? .restartsApp : .immediate)
        var ended: Set<AccountKey> = []
        do {
            let notes = try store.notes(app)
            state.ready = Set(notes.filter { $0.value.marks.isRefused != true }.keys)
            let auth = try current()
            ended = self.ended(notes, auth)
            state.ended = ended.isEmpty ? nil : ended
            if let auth {
                if let identity = auth.identity {
                    state.current = [app.key(identity)]
                    state.ready.formUnion(state.current)
                } else {
                    state.problem = Self.noIdentity
                }
            }
            state.ready.subtract(ended)
        } catch {
            state.problem = reason(error)
        }
        if !state.ready.isEmpty || !ended.isEmpty || state.problem != nil {
            state.presence = .inUse
        } else if desktop.isInstalled() || FileManager.default.fileExists(atPath: folder.path) {
            state.presence = .unused
        }
        return (state, ended)
    }

    /// The accounts whose copies no longer work: the server said so, or the app lost the account without
    /// CrossBar. Codex's Log Out and `codex login` both end the sign-in they find on the server.
    private func ended(_ notes: [AccountKey: SavedNote], _ auth: CodexAuth?) -> Set<AccountKey> {
        let key = auth?.identity.map(app.key)
        // Tokens that name no one can be anyone's, and a sign-in kept in the Keychain isn't in this file.
        let showsWhoLeft = (key != nil || auth?.refreshToken == nil) && !keepsSignInElsewhere()
        return Set(notes.filter { account, note in
            let isRefused = note.marks.isRefused == true
            if account == key { return isRefused && auth.map { sha256Hex($0.raw) } == note.digest }
            return isRefused || showsWhoLeft && note.marks.wasCurrent == true
        }.keys)
    }

    func plan(_ account: AccountKey) async -> ChangePlan {
        let (state, ended) = await look()
        var plan = ChangePlan(app: app, account: account, effect: state.effect)
        plan.isCurrent = state.current.contains(account)
        if ended.contains(account) {
            plan.refusal = SeatError.endedCopy.message
        } else if plan.isCurrent {
            return plan
        } else if let problem = state.problem {
            plan.refusal = problem
        } else if !state.ready.contains(account) {
            plan.refusal = SeatError.noCopy.message
        } else {
            plan.refusal = refusal()
        }
        return plan
    }

    private func refusal() -> String? {
        guard !keepsSignInElsewhere() else {
            return "To switch Codex accounts, set cli_auth_credentials_store to \"file\"."
        }
        do {
            return CodexProcesses(try processes.all()).refusal
        } catch {
            return reason(error)
        }
    }

    /// With this setting Codex reads the Keychain first, so a new `auth.json` would change nothing.
    private func keepsSignInElsewhere() -> Bool {
        guard let config = try? String(contentsOf: folder.appendingPathComponent("config.toml"), encoding: .utf8),
              let match = config.firstMatch(of: /(?m)^\s*cli_auth_credentials_store\s*=\s*["']([^"']*)["']/) else { return false }
        return match.1 != "file"
    }

    private static let noIdentity = "Codex is signed in with an API key instead of a ChatGPT account."

    /// Nil when Codex is signed out.
    private func current() throws -> CodexAuth? {
        let data: Data
        do {
            data = try Data(contentsOf: authFile)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch {
            throw SeatError("Codex's sign-in file couldn't be read.")
        }
        return try CodexAuth.parse(data)
    }

    func address(of account: AccountKey) async -> String? {
        if let auth = try? current(), auth.identity.map(app.key) == account { return auth.email }
        return (try? store.load(app, account)).flatMap { try? CodexAuth.parse($0.payload) }?.email
    }

    // MARK: Writing

    func capture() async throws {
        guard let auth = try current(), let identity = auth.identity else { return }
        try store.save(app, identity: identity, payload: auth.raw, marks: SavedMarks(wasCurrent: true), now: now())
    }

    /// `auth.json` is replaced or removed in one step, so it is one whole sign-in or the other, or none, and it
    /// names its account. Nothing has to be written.
    func recover(_ change: UnfinishedChange) async throws { _ = try current() }

    func change(to account: AccountKey, ending limit: SessionLimit) async throws -> SeatState {
        try await refuseEndedCopy(of: account)
        let before = try current()
        if let identity = before?.identity, app.key(identity) == account {
            try await capture()
            return await inspect()
        }
        guard let copy = try store.load(app, account) else { throw SeatError.noCopy }
        guard let target = try? CodexAuth.parse(copy.payload), target.identity == copy.identity else { throw SeatError.damagedCopy }
        let closed = try await replaceSignIn(from: before, to: account, with: target, ending: limit)
        store.markUsed(copy, app, marks: SavedMarks(wasCurrent: true), now: now())
        // The new sign-in is in place either way; a desktop app that doesn't reopen is opened by hand.
        await desktop.reopen(closed)
        return await inspect()
    }

    /// `codex login` and the app's Log Out end the sign-in they find on the server, so a new one is made apart
    /// from `auth.json` and only then put there.
    func prepareSignIn(_ account: AccountKey) async throws {
        // A Codex that still runs with the old account could write it back.
        if let refusal = refusal() { throw SeatError(refusal) }
        try saveOutgoing(current(), for: account, marks: SavedMarks(wasCurrent: true))
    }

    func adopt(_ signIn: NewSignIn, mayQuit: Bool) async throws -> SeatState {
        guard let target = try? CodexAuth.parse(signIn.payload), target.identity == signIn.identity else { throw SeatError.damagedCopy }
        let isCurrent = (try? current())?.identity.map(app.key) == signIn.account
        var closed: [AppInstance] = []
        try await store.adopt(signIn, isCurrent: isCurrent, marks: SavedMarks(wasCurrent: true), now: now()) {
            let isOpen = await !desktop.instances().isEmpty
            guard mayQuit || !isOpen else {
                throw SeatError("Codex is open. Quit it, then try again.")
            }
            closed = try await replaceSignIn(from: current(), to: signIn.account, with: target, ending: mayQuit ? .upTo(0) : .none)
        }
        await desktop.reopen(closed)
        return await inspect()
    }

    /// Asks the server about the account's copy before anything is quit for it. Only the access token it holds
    /// is used: renewing it would replace the refresh token.
    private func refuseEndedCopy(of account: AccountKey) async throws {
        let (notes, auth) = try (store.notes(app), current())
        guard auth?.identity.map(app.key) != account else { return }
        guard !ended(notes, auth).contains(account) else { throw SeatError.endedCopy }
        guard let copy = try store.load(app, account), let saved = try? CodexAuth.parse(copy.payload),
              let token = saved.accessToken, let expiry = jwtPayload(token)?["exp"] as? Double,
              Date(timeIntervalSince1970: expiry) > now().addingTimeInterval(60),
              await isRefused(token, saved.accountID) else { return }
        var marks = notes[account]?.marks ?? SavedMarks()
        marks.isRefused = true
        try? store.write(copy, app, marks: marks)
        throw SeatError.endedCopy
    }

    /// False as well when the answer takes too long. It isn't waited for then, even if it can't be cancelled.
    private func isRefused(_ token: String, _ accountID: String?) async -> Bool {
        let (answers, answer) = AsyncStream.makeStream(of: Bool.self)
        let question = Task { answer.yield(await check(token, accountID)) }
        let limit = Task {
            try? await Task.sleep(for: timing.check)
            answer.yield(false)
        }
        defer {
            question.cancel()
            limit.cancel()
        }
        return await answers.first { _ in true } ?? false
    }

    /// Quits the app, saves its sign-in and puts `target` in its place. Returns the copies of the app that were
    /// open, now closed. They reopen on failure only if the sign-in is safe.
    private func replaceSignIn(
        from before: CodexAuth?, to account: AccountKey, with target: CodexAuth, ending limit: SessionLimit
    ) async throws -> [AppInstance] {
        // Before quitting anything, so a sign-in that can't be kept doesn't cost the user an app restart.
        try saveOutgoing(before, for: account, marks: SavedMarks(wasCurrent: true))
        if let refusal = refusal() { throw SeatError(refusal) }

        let closed = try await desktop.quitAll(timing, name: "Codex") {
            try limit.check(ChangePlan(app: app, account: account, effect: .restartsApp))
        }
        do {
            try await waitForCodexToEnd()
            // Read after quitting: the desktop app may have renewed its tokens on the way out.
            let previous = try current()
            guard previous?.identity == before?.identity else {
                throw SeatError("Codex's account changed in the meantime. Try again.")
            }
            // From here on it is CrossBar that takes the account out, so the copy loses `wasCurrent`.
            try saveOutgoing(previous, for: account, marks: SavedMarks())
            try journal.begin(app, from: previous?.identity.map(app.key), to: account, now: now())
            try write(target, over: previous)
            return closed
        } catch {
            // The account still in place gets its mark back, in case the app loses it next.
            try? await capture()
            if (error as? SeatError)?.leftChanged != true { await desktop.reopen(closed) }
            throw error
        }
    }

    private func saveOutgoing(_ auth: CodexAuth?, for account: AccountKey, marks: SavedMarks) throws {
        guard let auth else { return }
        if let identity = auth.identity, app.key(identity) == account {
            // A new sign-in of the same account takes its place, so one that can't be kept is no loss.
            try? store.save(app, identity: identity, payload: auth.raw, marks: marks, now: now())
            return
        }
        guard let identity = auth.identity else { throw SeatError(Self.noIdentity) }
        try store.saveOutgoing(app, identity: identity, payload: auth.raw, marks: marks, now: now())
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
            throw SeatError("Codex was reopened before the account was changed. Try again.")
        }
    }

    /// Writes `target` and checks it; anything that goes wrong puts `previous` back.
    private func write(_ target: CodexAuth, over previous: CodexAuth?) throws {
        do {
            try put(target, replacing: previous)
        } catch {
            throw app.failed(error, putBack: restore(previous, insteadOf: target))
        }
    }

    private func restore(_ previous: CodexAuth?, insteadOf target: CodexAuth) -> Bool {
        guard case .success(let found) = Result(catching: current) else { return false }
        // A different sign-in belongs to another writer. This change has nothing left to undo.
        guard found != previous, found == target else { return true }
        do {
            try put(previous, replacing: target)
            return true
        } catch {
            // The rename can have succeeded even when the final flush failed.
            guard case .success(let after) = Result(catching: current) else { return false }
            return after != target
        }
    }

    private func put(_ auth: CodexAuth?, replacing expected: CodexAuth?) throws {
        let failed = SeatError("Codex's sign-in file couldn't be updated.")
        if let auth {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try replaceAuth(auth.raw, authFile) {
                guard try current() == expected else { throw failed }
            }
        } else {
            guard try current() == expected, unlink(authFile.path) == 0 else { throw failed }
        }
        guard try current() == auth else { throw failed }
    }
}

import Foundation

/// Where Claude Code keeps its sign-in, named as its own source names them (2.1.x): the Keychain item
/// `Claude Code-credentials`, whose account is `$USER`, or `claude-code-user` when that has characters outside
/// `[A-Za-z0-9._-]`, and `.claude.json` in the home folder. Only the default folder is supported, so
/// `CLAUDE_CONFIG_DIR` is not looked at: the app and a shell would see different ones.
struct ClaudeCodePaths: Sendable, Equatable {
    var service = "Claude Code-credentials"
    var account: String
    /// `~/.claude`, with the running sessions and the transcripts.
    var folder: URL
    var config: URL

    init(home: URL, environment: [String: String], userName: String) {
        let user = environment["USER"].flatMap { $0.isEmpty ? nil : $0 } ?? userName
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        account = !user.isEmpty && user.unicodeScalars.allSatisfy(allowed.contains) ? user : "claude-code-user"
        folder = home.appendingPathComponent(".claude", isDirectory: true)
        config = home.appendingPathComponent(".claude.json")
    }
}

/// The two parts that sign Claude Code in as one account.
struct ClaudeCodeLogin {
    /// `claudeAiOauth` in the Keychain item.
    var oauth: [String: Any]
    /// `oauthAccount` in the config.
    var account: [String: Any]?

    /// `accountUuid/organizationUuid`, as CrossBar names a Claude account. The tokens' own ids win; the
    /// config's account fills in for a sign-in from before Claude Code stored them with the tokens.
    var identity: String? {
        let own = nonEmpty(oauth["accountUuid"])
        guard let accountUUID = own ?? nonEmpty(account?["accountUuid"]) else { return nil }
        let organizationUUID = own != nil ? nonEmpty(oauth["organizationUuid"]) : nonEmpty(account?["organizationUuid"])
        return [accountUUID, organizationUUID].compactMap { $0 }.joined(separator: "/")
    }

    var refreshToken: String? { nonEmpty(oauth["refreshToken"]) }
    var email: String? { nonEmpty(account?["emailAddress"]) }

    /// False when the tokens and the config name different accounts. The two are written one after the other.
    var namesOneAccount: Bool {
        ["accountUuid", "organizationUuid"].allSatisfy { name in
            guard let own = nonEmpty(oauth[name]), let other = nonEmpty(account?[name]) else { return true }
            return own.lowercased() == other.lowercased()
        }
    }

    static func validated(_ payload: Data, identity: String) throws -> ClaudeCodeLogin {
        guard let login = parts(of: payload), login.identity == identity,
              login.namesOneAccount, login.refreshToken != nil else { throw SeatError.damagedCopy }
        return login
    }

    static let twoAccounts = SeatError("Claude Code's sign-in doesn't match its settings. Run /login in Claude Code.")

    /// What a saved copy holds, with sorted keys so an unchanged sign-in saves the same bytes.
    func payload() throws -> Data {
        var object: [String: Any] = ["claudeAiOauth": oauth]
        object["oauthAccount"] = account
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    static func parts(of payload: Data) -> ClaudeCodeLogin? {
        guard let object = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let oauth = object["claudeAiOauth"] as? [String: Any] else { return nil }
        return ClaudeCodeLogin(oauth: oauth, account: object["oauthAccount"] as? [String: Any])
    }
}

/// Claude Code in a terminal and in the VS Code extension. Only `claudeAiOauth` in the Keychain item and
/// `oauthAccount` in the config change; MCP servers' tokens and every other setting stay as they are.
///
/// A running session that has just spent the old account's refresh token drops the new one when it finds
/// another account in the Keychain. The copy CrossBar saved would then be worthless, so a change waits for
/// every session that uses this sign-in to end.
struct ClaudeCodeSeat: SeatAdapter {
    let app = SeatApp.claudeCode
    let paths: ClaudeCodePaths
    let item: any LoginItem
    let sessions: ClaudeCodeSessions
    let activity: any ClaudeActivity
    let store: any SavedSignInStore
    let journal: ChangeJournal
    let now: @Sendable () -> Date

    /// The Keychain item as it is now, with the parts of the sign-in in it.
    private struct Stored {
        var itemBytes: Data?
        /// Every entry of the item, which also holds MCP servers' tokens.
        var item: [String: Any]
        var configAccount: [String: Any]?
        /// Nil when Claude Code is signed out.
        var login: ClaudeCodeLogin?
    }

    // MARK: Reading

    func inspect() async -> SeatState {
        var state = SeatState(app: app, presence: .notInstalled, effect: .immediate)
        do {
            state.ready = try store.ready(app)
            if let login = try stored().login {
                if let identity = login.identity {
                    state.current = [app.key(identity)]
                    state.ready.formUnion(state.current)
                    if !login.namesOneAccount { state.problem = ClaudeCodeLogin.twoAccounts.message }
                } else {
                    state.problem = Self.noIdentity
                }
            }
        } catch {
            state.problem = reason(error)
        }
        state.presence = await presence(state)
        return state
    }

    private func presence(_ state: SeatState) async -> SeatPresence {
        let known = !state.ready.isEmpty || state.problem != nil
        guard known || [paths.folder, paths.config].contains(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            return .notInstalled
        }
        let entrypoints = await activity.recentEntrypoints()
        if !entrypoints.isDisjoint(with: ClaudeTranscripts.terminal) { return .inUse }
        // Sessions of the Claude app alone mean this one isn't used, even if it is signed in.
        if entrypoints.contains(ClaudeTranscripts.app) { return .unused }
        return known ? .inUse : .unused
    }

    func plan(_ account: AccountKey) async -> ChangePlan {
        let state = await inspect()
        var plan = ChangePlan(app: app, account: account, effect: .immediate)
        plan.isCurrent = state.current.contains(account)
        guard !plan.isCurrent else { return plan }
        if let problem = state.problem {
            plan.refusal = problem
        } else if !state.ready.contains(account) {
            plan.refusal = SeatError.noCopy.message
        } else {
            plan.refusal = refusal()
        }
        return plan
    }

    private func refusal() -> String? {
        do {
            switch try sessions.running().terminal {
            case 0: return nil
            case 1: return "A Claude Code session is running. Close it, then try again."
            case let count: return "\(count) Claude Code sessions are running. Close them, then try again."
            }
        } catch {
            return reason(error)
        }
    }

    private func refuseWhileRunning() throws {
        if let refusal = refusal() { throw SeatError(refusal) }
    }

    func address(of account: AccountKey) async -> String? {
        // The address is in the settings, so it is only the account's when they name the same one as the tokens.
        if let login = (try? stored())?.login, login.identity.map(app.key) == account, login.namesOneAccount { return login.email }
        return (try? store.load(app, account)).flatMap { ClaudeCodeLogin.parts(of: $0.payload) }?.email
    }

    private static let noIdentity = "Claude Code's account couldn't be determined. Run /login in Claude Code."

    // MARK: Writing

    func capture() async throws {
        // A sign-in with no refresh token stops working on its own, so a copy of it is worth nothing.
        guard let login = try stored().login, let identity = login.identity, login.refreshToken != nil else { return }
        try store.save(app, identity: identity, payload: login.payload(), now: now())
    }

    /// Makes the config follow the tokens. The Keychain item is written first and holds the newest tokens there
    /// are, so it is left alone.
    func recover(_ change: UnfinishedChange) async throws {
        let found = try stored()
        let configured = ClaudeCodeLogin(oauth: [:], account: found.configAccount).identity.map(app.key)
        guard let login = found.login else {
            // Signed out for a sign-in, with only the settings left to do.
            if change.target == nil, configured != nil, configured == change.previous { try finish(nil, replacing: found.configAccount) }
            return
        }
        // A new sign-in of the account in use: both halves name it, whichever sign-in each is from.
        if let configured, change.previous == configured, change.target == configured { return }
        let sides = [change.previous, change.target].compactMap { $0 }
        let owner: AccountKey?
        if nonEmpty(login.oauth["accountUuid"]) != nil {
            if found.configAccount != nil, login.namesOneAccount { return }
            owner = login.identity.map(app.key)
        } else {
            let (notes, session) = try (store.notes(app), app.session(in: login.payload()))
            owner = sides.first { session != nil && notes[$0]?.marks.session == session }
            // Tokens that name no one were renewed since. They are whole only if someone else has signed in.
            if owner == nil, let configured, !sides.contains(configured) { return }
        }
        guard let owner else { throw app.unsettled() }
        if configured == owner { return }
        if let configured, !sides.contains(configured) { throw app.unsettled() }
        let copy = try store.load(app, owner).flatMap { ClaudeCodeLogin.parts(of: $0.payload) }
        let account = copy?.account
        if account == nil {
            // Its copy has no settings either, so there is nothing to add.
            if found.configAccount == nil { return }
            // The other account's go, as in `write`. Anyone else's stay.
            guard copy != nil, let configured, sides.contains(configured) else { throw app.unsettled() }
        }
        guard ClaudeCodeLogin(oauth: login.oauth, account: account).namesOneAccount else { throw app.unsettled() }
        try finish(account, replacing: found.configAccount)
    }

    /// Writes the half of a change that was cut short that is still missing.
    private func finish(_ account: [String: Any]?, replacing previous: [String: Any]?) throws {
        guard refusal() == nil else {
            throw SeatError.unfinished("close all Claude Code sessions")
        }
        try writeConfigAccount(account, replacing: previous)
        guard try Self.equal(stored().configAccount, account) else { throw app.unsettled() }
    }

    func change(to account: AccountKey, ending limit: SessionLimit) async throws -> SeatState {
        let previous = try stored()
        if let identity = previous.login?.identity, app.key(identity) == account {
            try await capture()
            return await inspect()
        }
        guard let copy = try store.load(app, account) else { throw SeatError.noCopy }
        let target = try ClaudeCodeLogin.validated(copy.payload, identity: copy.identity)
        try replaceSignIn(previous, to: account, with: target)
        store.markUsed(copy, app, now: now())
        return await inspect()
    }

    /// Saves the current sign-in and puts `target` in its place.
    private func replaceSignIn(_ found: Stored, to account: AccountKey, with target: ClaudeCodeLogin) throws {
        var previous = found
        try saveOutgoing(previous, for: account)
        // Again right before writing: a session may have started, and the daemon may have renewed the
        // sign-in, since the user chose the account.
        try refuseWhileRunning()
        let latest = try stored()
        if latest.itemBytes != previous.itemBytes {
            guard latest.login?.identity == previous.login?.identity else { throw Self.changedMeanwhile }
            try saveOutgoing(latest, for: account)
            previous = latest
        }
        try journal.begin(app, from: previous.login?.identity.map(app.key), to: account, now: now())
        try write(target, over: previous)
    }

    func prepareSignIn(_ account: AccountKey) async throws {
        // A running session would drop the new sign-in, as in a change.
        try refuseWhileRunning()
        try saveOutgoing(stored(), for: account)
    }

    /// Claude Code keeps nothing open that would have to quit.
    func adopt(_ signIn: NewSignIn, mayQuit: Bool) async throws -> SeatState {
        let target = try ClaudeCodeLogin.validated(signIn.payload, identity: signIn.identity)
        let isCurrent = (try? stored())?.login?.identity.map(app.key) == signIn.account
        try await store.adopt(signIn, isCurrent: isCurrent, now: now()) {
            try replaceSignIn(stored(), to: signIn.account, with: target)
        }
        return await inspect()
    }

    private static let changedMeanwhile = SeatError("Claude Code's account changed in the meantime. Try again.")

    private func saveOutgoing(_ stored: Stored, for account: AccountKey) throws {
        guard let login = stored.login else { return }
        if let identity = login.identity, app.key(identity) == account {
            // A new sign-in of the same account takes its place, so one that can't be kept is no loss.
            if login.refreshToken != nil { try? store.save(app, identity: identity, payload: login.payload(), now: now()) }
            return
        }
        guard let identity = login.identity else { throw SeatError(Self.noIdentity) }
        // It would stop working on its own, and its copy with it.
        guard login.refreshToken != nil else { throw SeatError("The current sign-in can't be saved. Log out of Claude Code, then try again.") }
        try store.saveOutgoing(app, identity: identity, payload: login.payload(), now: now())
    }

    /// Writes the Keychain item, then the config, and reads both back. Anything that goes wrong puts the
    /// previous sign-in back.
    private func write(_ target: ClaudeCodeLogin, over previous: Stored) throws {
        do {
            var entries = previous.item
            entries["claudeAiOauth"] = target.oauth
            try item.write(JSONSerialization.data(withJSONObject: entries))
            // A copy can have no settings, when it was saved between Claude Code's own two writes. The previous
            // account's go all the same, or the two halves would name different accounts.
            if target.account != nil || previous.configAccount != nil { try writeConfigAccount(target.account, replacing: previous.configAccount) }
            let written = try stored()
            guard written.login?.identity == target.identity, written.login?.refreshToken == target.refreshToken else {
                throw SeatError("Claude Code's sign-in couldn't be updated.")
            }
        } catch {
            throw app.failed(error, putBack: restore(previous, insteadOf: target))
        }
    }

    private func restore(_ previous: Stored, insteadOf target: ClaudeCodeLogin) -> Bool {
        do {
            // An item that can't be read may hold newer tokens than the ones it would be replaced by.
            let bytes = try item.read()
            let found = try? stored(bytes)
            // The daemon can have written the old account's renewed tokens back. Those are newer than the
            // ones CrossBar holds and must not be replaced by them.
            if let login = found?.login, let identity = previous.login?.identity, login.identity == identity,
               login.refreshToken != previous.login?.refreshToken, login.refreshToken != target.refreshToken {
                // The config can name the new account by now.
                let renewed = ClaudeCodeLogin(oauth: login.oauth, account: previous.configAccount)
                try? store.save(app, identity: identity, payload: renewed.payload(), now: now())
            } else if bytes != previous.itemBytes {
                if let bytes = previous.itemBytes { try item.write(bytes) } else { try item.delete() }
            }
            if !Self.equal(try stored().configAccount, previous.configAccount) {
                try writeConfigAccount(previous.configAccount, replacing: target.account)
            }
            let restored = try stored()
            return restored.login?.identity == previous.login?.identity
                && Self.equal(restored.configAccount, previous.configAccount)
        } catch {
            return false
        }
    }

    private static func equal(_ a: [String: Any]?, _ b: [String: Any]?) -> Bool {
        a.map { NSDictionary(dictionary: $0) } == b.map { NSDictionary(dictionary: $0) }
    }

    // MARK: Files

    private func stored() throws -> Stored { try stored(item.read()) }

    private func stored(_ bytes: Data?) throws -> Stored {
        let account = try readConfig()?.config["oauthAccount"] as? [String: Any]
        guard let bytes else { return Stored(itemBytes: nil, item: [:], configAccount: account) }
        guard let entries = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else {
            throw SeatError("Claude Code's Keychain item is in an unsupported format.")
        }
        let login = (entries["claudeAiOauth"] as? [String: Any]).map { ClaudeCodeLogin(oauth: $0, account: account) }
        return Stored(itemBytes: bytes, item: entries, configAccount: account, login: login)
    }

    private func readConfig() throws -> (config: [String: Any], bytes: Data)? {
        do {
            let bytes = try Data(contentsOf: paths.config)
            guard let config = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return (config, bytes)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch {
            throw SeatError("Claude Code's config (\(paths.config.lastPathComponent)) couldn't be read.")
        }
    }

    /// Replaces only `oauthAccount`, keeping the file's permissions.
    private func writeConfigAccount(_ account: [String: Any]?, replacing previous: [String: Any]?) throws {
        let original = try readConfig()
        var config = original?.config ?? [:]
        guard Self.equal(config["oauthAccount"] as? [String: Any], previous) else { throw Self.changedMeanwhile }
        config["oauthAccount"] = account
        let data = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .withoutEscapingSlashes])
        do {
            try replaceAppFile(data, at: paths.config) {
                guard try readConfig()?.bytes == original?.bytes else { throw Self.changedMeanwhile }
            }
        } catch let error as SeatError {
            throw error
        } catch {
            throw SeatError("Claude Code's config couldn't be updated. Try again.")
        }
    }
}

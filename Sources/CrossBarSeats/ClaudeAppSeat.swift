import CrossBarSessions
import Foundation

/// The Claude app. A change quits it, replaces its sign-in files and opens it again, which ends the Code
/// sessions running in it.
struct ClaudeAppSeat: SeatAdapter {
    let app = SeatApp.claudeApp
    let paths: ClaudeAppPaths
    let desktop: any ManagedApp
    let processes: any ProcessList
    let sessions: ClaudeCodeSessions
    let activity: any ClaudeActivity
    let store: any SavedSignInStore
    let journal: ChangeJournal
    let timing: AppTiming
    let now: @Sendable () -> Date

    private struct Current {
        /// `accountUuid/organizationUuid`. Nil when the files don't settle which one it is.
        var identity: String?
        /// A saved copy holds the same session, so the identity was settled before.
        var isKnown: Bool
        /// Copies of the same session under an organization that the settings and the log both contradict.
        var misfiled: [AccountKey] = []
        var login: ClaudeAppLogin
    }

    // MARK: Reading

    func inspect() async -> SeatState {
        let running = await !desktop.instances().isEmpty
        var state = SeatState(app: app, presence: .notInstalled, effect: running ? .restartsApp : .immediate)
        var signedIn = false
        do {
            let ended = try endedCopies()
            state.ready = try store.ready(app).subtracting(ended)
            if let current = try current() {
                signedIn = true
                if let identity = current.identity {
                    state.current = [app.key(identity)]
                    state.ready.formUnion(state.current)
                } else {
                    state.problem = Self.noIdentity
                }
            }
            let left = ended.subtracting(state.current)
            state.ended = left.isEmpty ? nil : left
        } catch {
            state.problem = reason(error)
        }
        guard FileManager.default.fileExists(atPath: paths.config.path) || desktop.isInstalled() else { return state }
        state.presence = await isUsed(signedIn: signedIn, running: running, state) ? .inUse : .unused
        return state
    }

    private func isUsed(signedIn: Bool, running: Bool, _ state: SeatState) async -> Bool {
        let entrypoints = await activity.recentEntrypoints()
        if entrypoints.contains(ClaudeTranscripts.app) { return true }
        // Someone who only chats leaves no session, but the app writes to its log whenever it runs.
        let logged = (try? FileManager.default.attributesOfItem(atPath: paths.log.path))?[.modificationDate] as? Date
        if signedIn, running || logged.map({ now().timeIntervalSince($0) < ClaudeTranscripts.window }) == true { return true }
        return entrypoints.isDisjoint(with: ClaudeTranscripts.terminal) && (signedIn || !state.ready.isEmpty)
    }

    func plan(_ account: AccountKey) async -> ChangePlan {
        let state = await inspect()
        var plan = ChangePlan(app: app, account: account, effect: state.effect)
        plan.isCurrent = state.current.contains(account)
        // Signing in again to the account in use quits the app as well.
        if state.effect == .restartsApp {
            do {
                plan.runningSessions = try runningSessions()
            } catch {
                plan.refusal = reason(error)
                return plan
            }
        }
        guard !plan.isCurrent else { return plan }
        if let problem = state.problem {
            plan.refusal = problem
        } else if !state.ready.contains(account) {
            plan.refusal = ((try? endedCopies())?.contains(account) == true ? SeatError.endedCopy : .noCopy).message
        } else {
            plan.refusal = await refusal()
        }
        return plan
    }

    private func runningSessions() throws -> Int {
        do {
            return try sessions.running().claudeApp
        } catch {
            throw SeatError("CrossBar couldn't count Code sessions in Claude Desktop. Try again.")
        }
    }

    /// A second Claude window keeps its own sign-in in another folder but shares the app's log, so a change
    /// could neither tell the two apart when it quits the app nor trust the account the log names.
    private func refusal() async -> String? {
        let instances = await desktop.instances()
        guard !instances.isEmpty else { return nil }
        do {
            let table = ProcessTable(try processes.all())
            for instance in instances {
                guard let arguments = table[instance.pid]?.arguments else {
                    return "CrossBar couldn't check whether Claude is open."
                }
                if let folder = Self.dataFolder(arguments),
                   URL(fileURLWithPath: folder).standardizedFileURL.path != paths.folder.standardizedFileURL.path {
                    return "Another copy of Claude is open. Quit it, then try again."
                }
            }
            return nil
        } catch {
            return reason(error)
        }
    }

    private static func dataFolder(_ arguments: [String]) -> String? {
        let option = "--user-data-dir"
        for (index, argument) in arguments.enumerated() {
            if argument.hasPrefix(option + "=") { return String(argument.dropFirst(option.count + 1)) }
            if argument == option, index + 1 < arguments.count { return arguments[index + 1] }
        }
        return nil
    }

    private static let noIdentity = "Claude Desktop's account couldn't be determined. Open the app and wait for it to load."

    /// Nil when the Claude app isn't installed or is signed out.
    private func current() throws -> Current? {
        guard FileManager.default.fileExists(atPath: paths.config.path) else { return nil }
        return try resolve(ClaudeAppFiles.read(paths))
    }

    /// Names a sign-in from the app's settings. They hold the account and the organization in use, while the
    /// log can name the account of another Claude window.
    private func resolve(_ login: ClaudeAppLogin) throws -> Current? {
        guard login.hasTokens, let accountID = login.accountID else { return nil }
        let prefix = accountID + "/"
        let known = try copies().filter { $0.login.isSameSession(as: login) && $0.identity.hasPrefix(prefix) }.map(\.identity)
        let logged = ClaudeLog.currentIdentity(log: paths.log).map(\.folderKey).flatMap { $0.hasPrefix(prefix) ? $0 : nil }
        let configured = login.organizationID.map { prefix + $0 }
        if let configured, configured == logged {
            return Current(
                identity: configured, isKnown: known.contains(configured),
                misfiled: known.filter { $0 != configured }.map(app.key), login: login)
        }
        // Versions of CrossBar before this one replaced the cookies but not the organization next to them,
        // so a copy of this very session is a better witness than the settings alone.
        if let copy = known.first(where: { $0 == configured }) ?? known.first(where: { $0 == logged }) ?? known.first {
            let isAlone = configured != nil && copy != configured && logged != nil && copy != logged
            return Current(identity: isAlone ? nil : copy, isKnown: !isAlone, login: login)
        }
        // The same account in two organizations: one of the two is out of date and nothing says which.
        guard configured == nil || logged == nil else { return Current(identity: nil, isKnown: false, login: login) }
        return Current(identity: configured ?? logged, isKnown: false, login: login)
    }

    private func copies() throws -> [(identity: String, login: ClaudeAppLogin)] {
        try store.copies(app).compactMap { copy in Self.login(copy).map { (copy.identity, $0) } }
    }

    private static func login(_ copy: SavedSignIn) -> ClaudeAppLogin? {
        try? JSONDecoder().decode(ClaudeAppLogin.self, from: copy.payload)
    }

    /// The current sign-in once it stays the same. While the app loads a new one, its settings can pair the
    /// old account with the new organization for a moment, and a copy saved then would belong to no one.
    private func settled() async throws -> Current? {
        guard let first = try current() else { return nil }
        if first.isKnown { return first }
        try? await Task.sleep(for: timing.settle)
        guard let second = try current() else { return nil }
        guard second.identity == first.identity, second.login.isUnchanged(since: first.login) else {
            return Current(identity: nil, isKnown: false, login: second.login)
        }
        return second
    }

    // MARK: Ended sessions

    /// Log Out in the Claude app ends the account's session on the server, so a copy saved before it can only
    /// open the app signed out and isn't offered. It is kept all the same: every Claude window writes to this
    /// log, and the logout can be another one's. Only a change that opened the copy itself forgets it.
    private func endedCopies() throws -> Set<AccountKey> {
        let copies = try store.copies(app)
        guard !copies.isEmpty else { return [] }
        let logouts = Dictionary(
            ClaudeAppLog.endedSessions(log: paths.log).map { (app.key($0.key), $0.value) }, uniquingKeysWith: max)
        return Set(copies.compactMap { copy in
            let key = app.key(copy.identity)
            return logouts[key].map { copy.seenAt <= $0 } == true ? key : nil
        })
    }

    // MARK: Writing

    func capture() async throws {
        guard let current = try await settled(), let identity = current.identity, current.login.isComplete else { return }
        // A running app can name the next organization before its cookies follow, so a copy is refiled only
        // once the app has quit and written everything.
        if !current.misfiled.isEmpty, await !desktop.instances().isEmpty { return }
        let payload = try current.login.inOrganization(of: identity).payload()
        try store.save(app, identity: identity, payload: payload, now: now())
        guard try store.load(app, app.key(identity))?.payload == payload else { return }
        for key in current.misfiled { try store.forget(app, key) }
    }

    func recover(_ change: UnfinishedChange) async throws {
        guard FileManager.default.fileExists(atPath: paths.config.path) else { return }
        let login = try ClaudeAppFiles.read(paths)
        guard !login.isSignedOut, try !isLoaded(login, since: change.since) else { return }
        // A running app writes its own state over these files when it quits.
        guard await desktop.instances().isEmpty else {
            throw SeatError.unfinished("quit Claude Desktop")
        }
        let (previous, target) = try (whole(change.previous), whole(change.target))
        let signedOut = ClaudeAppLogin.signedOut(login.cookieSchema)
        // The settings are written in one step, so an account next to its own cookies is whole. One that could
        // not be undone still has to be, unless the app has renewed its tokens and so did load it.
        if let previous, login.isWhole(like: previous) { return }
        if let target, login.isWhole(like: target), change.phase == .changing || !login.hasTokens(of: target) { return }
        // Only a mix of what CrossBar wrote or has a copy of may be replaced.
        let known = [previous, target, signedOut].compactMap { $0 }
        guard known.contains(where: login.hasTokens), known.contains(where: login.hasCookies),
              let back = change.previous == nil ? signedOut : previous ?? target else { throw app.unsettled() }
        guard restore(back) else { throw app.unsettled() }
    }

    /// Whether the app itself loaded this sign-in after `date`. Another window can log the same account, so
    /// the session must not be one saved for someone else either.
    private func isLoaded(_ login: ClaudeAppLogin, since date: Date) throws -> Bool {
        guard login.isComplete, let identity = try resolve(login)?.identity,
              ClaudeAppLog.identity(in: paths.log, since: date) == identity else { return false }
        return (try? store.requireOneAccount(app, identity: identity, payload: login.payload())) != nil
    }

    /// The saved sign-in of an account, when it is one the app could open with.
    private func whole(_ account: AccountKey?) throws -> ClaudeAppLogin? {
        guard let account, let copy = try store.load(app, account), let login = Self.login(copy), login.isComplete else { return nil }
        return login.inOrganization(of: copy.identity)
    }

    func change(to account: AccountKey, ending limit: SessionLimit) async throws -> SeatState {
        let before = try await keepable()
        if let identity = before?.identity, app.key(identity) == account {
            try await capture()
            return await inspect()
        }
        guard let copy = try store.load(app, account) else { throw SeatError.noCopy }
        guard try !endedCopies().contains(account) else { throw SeatError.endedCopy }
        guard let saved = Self.login(copy), saved.isComplete, let accountID = saved.accountID,
              copy.identity.hasPrefix(accountID + "/") else { throw SeatError.damagedCopy }
        let target = saved.inOrganization(of: copy.identity)
        let (closed, previous) = try await replaceSignIn(from: before, to: account, signingOut: false, ending: limit) { _ in target }
        // A closed app loads the new sign-in when it is next opened.
        if !closed.isEmpty {
            do {
                try await reopen(closed, expecting: copy.identity)
            } catch {
                throw await undo(error, from: copy.identity, to: previous, closed)
            }
        }
        store.markUsed(copy, app, now: now())
        return await inspect()
    }

    /// Opens the Claude app on its sign-in screen, so another account can sign in. A signed-in app is quit and
    /// signed out on this Mac only: the account's session stays alive on the server, unlike with the app's
    /// own Log Out, so its saved sign-in keeps working.
    func beginSignIn(_ account: AccountKey, ending limit: SessionLimit) async throws {
        if let refusal = await refusal() { throw SeatError(refusal) }
        var closed: [AppInstance] = []
        if let before = try await keepable() {
            closed = try await replaceSignIn(from: before, to: account, signingOut: true, ending: limit) { .signedOut($0.cookieSchema) }.closed
        }
        do {
            try await desktop.open(closed.first?.bundle)
        } catch {
            throw SeatError("Claude Desktop is signed out, but it couldn't be opened. Open it to sign in.")
        }
    }

    /// The current sign-in, or nil when the app is signed out. Throws when there is one that CrossBar could
    /// not put back later.
    private func keepable() async throws -> Current? {
        guard let current = try await settled() else {
            guard try ClaudeAppFiles.read(paths).isSignedOut else { throw Self.incomplete }
            return nil
        }
        guard current.identity != nil else { throw SeatError(Self.noIdentity) }
        guard current.login.isComplete else { throw Self.incomplete }
        return current
    }

    private static let incomplete = SeatError("Claude Desktop isn't fully signed in. Finish signing in, then try again.")

    /// Quits the Claude app, saves its sign-in and writes the one `replacement` makes from it. Returns the
    /// copies of the app that were open, now closed, and the sign-in that was replaced. When something fails
    /// the app is opened again as it was, unless its sign-in is left in doubt: it would write over what is
    /// needed to settle that.
    private func replaceSignIn(
        from before: Current?, to account: AccountKey, signingOut: Bool, ending limit: SessionLimit,
        _ replacement: (ClaudeAppLogin) -> ClaudeAppLogin
    ) async throws -> (closed: [AppInstance], previous: ClaudeAppLogin) {
        if let refusal = await refusal() { throw SeatError(refusal) }
        let closed = try await desktop.quitAll(timing, name: "Claude Desktop") {
            let count = try runningSessions()
            try limit.check(ChangePlan(app: app, account: account, effect: .restartsApp, runningSessions: count))
        }
        do {
            // Read after quitting: the app may have renewed its tokens on the way out.
            var previous = try ClaudeAppFiles.read(paths)
            let identity = try resolve(previous)?.identity
            guard identity == before?.identity, identity != nil || previous.isSignedOut else {
                throw SeatError("Claude Desktop's account changed in the meantime. Try again.")
            }
            if let identity {
                guard previous.isComplete else { throw Self.incomplete }
                previous = previous.inOrganization(of: identity)
                try store.saveOutgoing(app, identity: identity, payload: previous.payload(), now: now())
            }
            guard await desktop.instances().isEmpty else {
                throw SeatError("Claude Desktop was reopened before the account was changed. Try again.")
            }
            try journal.begin(app, from: identity.map(app.key), to: signingOut ? nil : account, now: now())
            do {
                try write(replacement(previous), over: previous)
            } catch {
                throw app.failed(error, putBack: restore(previous))
            }
            return (closed, previous)
        } catch {
            if (error as? SeatError)?.leftChanged != true { await desktop.reopen(closed) }
            throw error
        }
    }

    private func write(_ login: ClaudeAppLogin, over previous: ClaudeAppLogin) throws {
        try ClaudeAppFiles.write(login, previous: previous, paths)
        guard try holds(login) else { throw SeatError("Claude Desktop's files couldn't be updated.") }
    }

    private func restore(_ previous: ClaudeAppLogin) -> Bool {
        if (try? holds(previous)) == true { return true }
        try? ClaudeAppFiles.write(previous, previous: previous, paths)
        return (try? holds(previous)) == true
    }

    private func holds(_ login: ClaudeAppLogin) throws -> Bool {
        let found = try ClaudeAppFiles.read(paths)
        return found.config == login.config && found.cookies.count == login.cookies.count
            && login.cookies.allSatisfy(found.cookies.contains)
    }

    /// Puts the previous sign-in back after the app did not load the new one, and returns what to tell.
    private func undo(
        _ cause: any Error, from identity: String, to previous: ClaudeAppLogin, _ closed: [AppInstance]
    ) async -> SeatError {
        do {
            // The app has to be closed first: it writes its own state over these files when it quits.
            _ = try await desktop.quitAll(timing, name: "Claude Desktop", reopenOnFailure: false) {
                try SessionLimit.upTo(0).check(ChangePlan(app: app, account: app.key(identity), effect: .restartsApp, runningSessions: runningSessions()))
            }
        } catch {
            return SeatError(SeatError.unfinished("quit Claude Desktop").message, leftChanged: true, cause: reason(cause))
        }
        if cause is SessionEnded {
            try? store.forget(app, app.key(identity))
        } else if let current = try? current(), current.identity == identity, current.login.isComplete,
                  let payload = try? current.login.inOrganization(of: identity).payload() {
            // The app may have loaded the account after all and renewed its tokens, which ends the copy's.
            try? store.save(app, identity: identity, payload: payload, now: now())
        }
        let back = restore(previous)
        if back { await desktop.reopen(closed) }
        return app.failed(cause, putBack: back)
    }

    /// The app opened on the logout page: the server no longer accepts the saved session.
    private struct SessionEnded: LocalizedError {
        var errorDescription: String? { SeatError.endedCopy.message }
    }

    /// Opens the app and waits for its log to name the account it loaded. The settings file proves nothing
    /// here, because CrossBar has just written the account into it.
    private func reopen(_ closed: [AppInstance], expecting identity: String) async throws {
        let offset = ClaudeLog.size(of: paths.log)
        do {
            try await desktop.open(closed.first?.bundle)
        } catch {
            throw SeatError("Claude Desktop couldn't be reopened.")
        }
        let deadline = ContinuousClock.now + timing.confirm
        var loaded = ClaudeAppLog.identity(in: paths.log, after: offset)
        while loaded == nil, ContinuousClock.now < deadline {
            if ClaudeAppLog.loggedOutSince(offset, in: paths.log) { throw SessionEnded() }
            try? await Task.sleep(for: timing.poll)
            loaded = ClaudeAppLog.identity(in: paths.log, after: offset)
        }
        guard let loaded else {
            throw SeatError("The account took too long to load. Try again, or sign in again.")
        }
        guard loaded == identity else {
            throw SeatError("The saved sign-in is for a different account. Sign in again.")
        }
    }
}

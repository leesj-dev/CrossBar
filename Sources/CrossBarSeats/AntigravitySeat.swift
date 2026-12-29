import Foundation

/// Antigravity: one Keychain item that the desktop app and `agy` share. The sign-ins CrossBar reads limits
/// with are separate and stay as they are.
///
/// The item's value may not say whose it is, and it changes whenever a token is renewed, so its bytes say
/// nothing. The account is taken from everything that does name one (see `current`), and an item whose
/// account can't be told is never saved or replaced.
struct AntigravitySeat: SeatAdapter {
    static let service = "gemini"
    /// The item's account name depends on the kind of sign-in Antigravity uses. See `AntigravityItem`.
    static let unifiedAccount = "antigravity-unified"
    static let plainAccount = "antigravity"

    struct Paths: Sendable {
        /// `~/.gemini`
        var gemini: URL
        var logs: URL
        var scope: URL
        var unifiedFlag: URL { Self.unifiedFlag(in: gemini) }

        static func unifiedFlag(in gemini: URL) -> URL { gemini.appendingPathComponent("antigravity-unified-session") }

        init(home: URL) {
            gemini = home.appendingPathComponent(".gemini", isDirectory: true)
            logs = gemini.appendingPathComponent("antigravity-cli/log", isDirectory: true)
            scope = home.appendingPathComponent("Library/Application Support/Antigravity/credential-user-scope")
        }
    }

    let app = SeatApp.antigravity
    let paths: Paths
    let item: any LoginItem
    let desktop: any ManagedApp
    let processes: any ProcessList
    let store: any SavedSignInStore
    let journal: ChangeJournal
    let timing: AppTiming
    let now: @Sendable () -> Date

    private struct Current {
        var value: Data
        var session: String?
        /// Nil when it can't be told, or when two sources disagree.
        var key: AccountKey?
        /// The address, when something names it. Otherwise it is in the copy for `key`.
        var email: String?
        /// The app's tag for the account, when it was written for this sign-in.
        var scope: String?
        /// Nothing but agy's log names the account. An agy that started before this sign-in can write one too.
        var isOnlyLogged = false
    }

    // MARK: Reading

    func inspect() async -> SeatState {
        let running = await !desktop.instances().isEmpty
        var state = SeatState(app: app, presence: .notInstalled, effect: running ? .restartsApp : .immediate)
        do {
            state.ready = try store.ready(app)
            if let current = try current() {
                if let key = current.key {
                    state.current = [key]
                    state.ready.insert(key)
                } else {
                    state.problem = Self.noIdentity
                }
            }
        } catch {
            state.problem = reason(error)
        }
        if !state.ready.isEmpty || state.problem != nil {
            state.presence = .inUse
        } else if desktop.isInstalled() || FileManager.default.fileExists(atPath: paths.gemini.appendingPathComponent("antigravity-cli").path) {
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
        } else if let note = try? store.notes(app)[account] {
            plan.refusal = refusal() ?? refusal(for: note)
        } else {
            plan.refusal = SeatError.noCopy.message
        }
        return plan
    }

    private func refusal() -> String? {
        do {
            return AntigravityProcesses(try processes.all(), ownPID: getpid()).refusal
        } catch {
            return reason(error)
        }
    }

    /// Antigravity keeps some sign-in state outside the item. A copy only works with the state it was saved
    /// with, and CrossBar doesn't replace that state.
    private func refusal(for note: SavedNote) -> String? {
        note.marks.surroundings == AntigravitySurroundings(gemini: paths.gemini).mark ? nil
            : "Antigravity has changed since this sign-in was saved. Sign in again."
    }

    func address(of account: AccountKey) async -> String? {
        if let current = try? current(), current.key == account, let email = current.email { return email }
        return (try? store.load(app, account))?.identity
    }

    private static let noIdentity = "Antigravity's account couldn't be determined. Run agy in Terminal once, or sign in again."

    /// Nil when Antigravity is signed out.
    private func current() throws -> Current? {
        guard let value = try item.read() else {
            // Another version may keep the sign-in under another name, and would ignore this one.
            guard try !item.serviceHasItem() else {
                throw SeatError("Antigravity's sign-in couldn't be found.")
            }
            return nil
        }
        guard let login = AntigravityLogin(value) else { return Current(value: value) }
        let modified = try item.modifiedAt()
        let notes = try store.notes(app)

        var emails = Set([login.email].compactMap { $0 })
        var scope: String?
        if let modified {
            // agy names the account once it has loaded the item. The item's date is in whole seconds.
            emails.formUnion(AntigravityLogs(folder: paths.logs).emails(after: modified.addingTimeInterval(1)))
            // The app writes its tag after it has asked Google who the sign-in belongs to.
            scope = AntigravityScope(file: paths.scope).flatMap { $0.writtenAt > modified.addingTimeInterval(1) ? $0.tag : nil }
            // Both speak of the item as it was at `modified`, which must still be the value read above.
            guard try item.read() == value else { return Current(value: value) }
        }
        // An app that is still open with another account writes that one's tag, and an update can make the tags
        // another way. So a tag only counts for a value that doesn't name its account.
        let isNamed = login.email != nil
        var keys = Set(emails.map(app.key))
        for (key, note) in notes {
            if let session = login.session, note.marks.session == session { keys.insert(key) }
            if !isNamed, let scope, note.marks.scope == scope { keys.insert(key) }
        }
        guard keys.count == 1, let key = keys.first else { return Current(value: value, session: login.session) }
        let marks = notes[key]?.marks
        // The app loaded someone else than the account everything else names.
        if !isNamed, let scope, let saved = marks?.scope, saved != scope { return Current(value: value, session: login.session) }
        let isSaved = login.session != nil && marks?.session == login.session
        // Two copies with one tag could not be told apart by it.
        if let tag = scope, notes.contains(where: { $0.key != key && $0.value.marks.scope == tag }) { scope = nil }
        return Current(
            value: value, session: login.session, key: key, email: emails.first,
            // The tag of a copy of this same sign-in still holds after the item was renewed.
            scope: scope ?? (isSaved ? marks?.scope : nil),
            isOnlyLogged: !isNamed && !isSaved && (scope == nil || marks?.scope != scope))
    }

    // MARK: Writing

    func capture() async throws {
        guard let current = try current() else { return }
        guard current.key != nil else { throw SeatError(Self.noIdentity) }
        guard current.session != nil else { return }
        try save(current) { try store.save(app, identity: $0, payload: current.value, marks: $1, now: now()) }
    }

    private func saveOutgoing(_ current: Current?) throws {
        guard let current else { return }
        guard current.key != nil else { throw SeatError(Self.noIdentity) }
        guard current.session != nil else {
            throw SeatError("The current sign-in can't be saved. Sign out of Antigravity, then try again.")
        }
        try save(current) { try store.saveOutgoing(app, identity: $0, payload: current.value, marks: $1, now: now()) }
    }

    private func save(_ current: Current, _ body: (String, SavedMarks) throws -> Void) throws {
        guard let key = current.key,
              let identity = try current.email ?? store.load(app, key)?.identity,
              // A log line alone doesn't replace the copy of another sign-in.
              try !current.isOnlyLogged || store.notes(app)[key] == nil else { throw SeatError(Self.noIdentity) }
        try body(identity, SavedMarks(
            session: current.session, surroundings: AntigravitySurroundings(gemini: paths.gemini).mark, scope: current.scope))
    }

    /// The item is replaced in one step, so it is one whole sign-in or the other. It is in doubt when nothing
    /// names its account, or when the app opened with it and the way back failed.
    func recover(_ change: UnfinishedChange) async throws {
        guard let current = try current() else { return }
        let target = try change.target.flatMap { try store.load(app, $0) }
        // Any other bytes are what the app has written since.
        let isTarget = target?.payload == current.value
        if current.key != nil, change.phase == .changing || !isTarget { return }
        guard await isQuit() else { throw SeatError.unfinished("quit Antigravity and agy") }
        // Only what CrossBar has a copy of may be replaced.
        guard isTarget else { throw app.unsettled() }
        guard let account = change.previous else { return try write(nil) }
        guard let previous = try store.load(app, account), let note = try store.notes(app)[account],
              refusal(for: note) == nil else { throw app.unsettled() }
        try write(previous.payload)
    }

    /// Whether nothing holds the sign-in in memory. An unreadable process list counts as still running.
    private func isQuit() async -> Bool {
        guard await desktop.instances().isEmpty, let found = try? processes.all() else { return false }
        let running = AntigravityProcesses(found, ownPID: getpid())
        return running.refusal == nil && running.appServer == 0
    }

    func change(to account: AccountKey, ending limit: SessionLimit) async throws -> SeatState {
        let before = try current()
        if before?.key == account {
            try await capture()
            return await inspect()
        }
        guard let note = try store.notes(app)[account], let copy = try store.load(app, account) else {
            throw SeatError.noCopy
        }
        guard let target = AntigravityLogin(copy.payload), target.session != nil, target.session == note.marks.session,
              target.email.map({ app.key($0) == account }) != false else { throw SeatError.damagedCopy }
        let (closed, previous) = try await replaceSignIn(from: before, to: account, with: copy.payload, ending: limit) { refusal(for: note) }
        if !closed.isEmpty {
            do {
                try await reopen(closed, note.marks)
            } catch {
                throw await undo(error, note.marks, copy, to: previous, closed)
            }
        }
        store.markUsed(copy, app, marks: note.marks, now: now())
        return await inspect()
    }

    /// Opens Antigravity signed out, so another account can sign in. The sign-in is only taken out of the
    /// Keychain item, never ended on the server, so its saved copy keeps working.
    func beginSignIn(_ account: AccountKey, ending limit: SessionLimit) async throws {
        if let refusal = refusal() { throw SeatError(refusal) }
        var closed: [AppInstance] = []
        if let before = try current() {
            closed = try await replaceSignIn(from: before, to: account, with: nil, ending: limit) { nil }.closed
        }
        do {
            try await desktop.open(closed.first?.bundle)
        } catch {
            throw SeatError("Antigravity is signed out, but it couldn't be opened. Open it to sign in.")
        }
    }

    /// Quits Antigravity, saves its sign-in and puts `value` in its place, or nothing when nil. Returns the
    /// copies of the app that were open, now closed, and the value that was replaced. When something fails
    /// the app is opened again as it was.
    private func replaceSignIn(
        from before: Current?, to account: AccountKey, with value: Data?, ending limit: SessionLimit, refusing extra: () -> String?
    ) async throws -> (closed: [AppInstance], previous: Data?) {
        // Before quitting: a renewal on the way out leaves the item without a trace of its account, and this
        // copy is what recognizes it then.
        try saveOutgoing(before)
        if let refusal = refusal() ?? extra() { throw SeatError(refusal) }
        let closed = try await quit(account, ending: limit, reopenOnFailure: true)
        do {
            let previous = try current()
            guard previous?.key == before?.key else {
                throw SeatError("Antigravity's account changed in the meantime. Try again.")
            }
            try saveOutgoing(previous)
            // Again right before writing: agy may have been started while the app was quitting.
            if let refusal = refusal() ?? extra() { throw SeatError(refusal) }
            guard await desktop.instances().isEmpty else {
                throw SeatError("Antigravity was reopened before the account was changed. Try again.")
            }
            try journal.begin(app, from: previous?.key, to: value == nil ? nil : account, now: now())
            do {
                try write(value)
            } catch {
                throw app.failed(error, putBack: restore(previous?.value))
            }
            return (closed, previous?.value)
        } catch {
            if (error as? SeatError)?.leftChanged != true { await desktop.reopen(closed) }
            throw error
        }
    }

    /// Quits the app and waits for its server, which holds the sign-in and could write it back.
    private func quit(_ account: AccountKey, ending limit: SessionLimit, reopenOnFailure: Bool) async throws -> [AppInstance] {
        let closed = try await desktop.quitAll(timing, name: "Antigravity", reopenOnFailure: reopenOnFailure) {
            try limit.check(ChangePlan(app: app, account: account, effect: .restartsApp))
        }
        let deadline = ContinuousClock.now + timing.quit
        while true {
            // An unreadable process list counts as still running.
            if let found = try? processes.all(), AntigravityProcesses(found, ownPID: getpid()).appServer == 0 { return closed }
            guard ContinuousClock.now < deadline else {
                if reopenOnFailure { await desktop.reopen(closed) }
                throw SeatError("Antigravity is still running in the background. Quit it, then try again.")
            }
            try? await Task.sleep(for: timing.poll)
        }
    }

    private func write(_ value: Data?) throws {
        if let value { try item.write(value) } else { try item.delete() }
        guard try item.read() == value else { throw SeatError("Antigravity's Keychain item couldn't be updated.") }
    }

    private func restore(_ previous: Data?) -> Bool {
        if case .success(let found) = Result(catching: item.read), found == previous { return true }
        return (try? write(previous)) != nil
    }

    /// Opens the app and waits for it to tag the account it loaded.
    private func reopen(_ closed: [AppInstance], _ marks: SavedMarks) async throws {
        let opened = now()
        do {
            try await desktop.open(closed.first?.bundle)
        } catch {
            throw SeatError("Antigravity couldn't be reopened.")
        }
        let deadline = ContinuousClock.now + timing.confirm
        var tag: String?
        while ContinuousClock.now < deadline {
            tag = AntigravityScope(file: paths.scope).flatMap { $0.writtenAt >= opened ? $0.tag : nil }
            if let tag, marks.scope == nil || tag == marks.scope { break }
            try? await Task.sleep(for: timing.poll)
        }
        if let tag, let expected = marks.scope, tag != expected {
            throw SeatError("The saved sign-in is for a different account. Sign in again.")
        }
        // Offline the app writes no tag. What it does with a sign-in it can't use shows in the item instead.
        guard let value = try item.read(), AntigravityLogin(value)?.session == marks.session else {
            throw SeatError("Antigravity didn't accept the saved sign-in. Sign in again.")
        }
    }

    /// Puts the previous sign-in back after the app did not load the new one, and returns what to tell.
    private func undo(
        _ cause: any Error, _ marks: SavedMarks, _ copy: SavedSignIn, to previous: Data?, _ closed: [AppInstance]
    ) async -> SeatError {
        do {
            // The app has to be closed first: it would write its own sign-in over the one put back.
            _ = try await quit(app.key(copy.identity), ending: .upTo(0), reopenOnFailure: false)
        } catch {
            return app.failed(cause, putBack: false)
        }
        // The app may have renewed the new account's tokens before it was closed.
        if let value = try? item.read(), value != copy.payload, AntigravityLogin(value)?.session == marks.session {
            try? store.save(app, identity: copy.identity, payload: value, marks: marks, now: now())
        }
        let back = restore(previous)
        if back { await desktop.reopen(closed) }
        return app.failed(cause, putBack: back)
    }
}

/// Antigravity's item as this Mac has it now: `antigravity-unified` while the flag file for that kind of
/// sign-in is there, `antigravity` without it. The other one is left alone, as it can be out of date.
struct AntigravityItem: LoginItem {
    let flag: URL
    let unified: any LoginItem
    let plain: any LoginItem

    private var item: any LoginItem { FileManager.default.fileExists(atPath: flag.path) ? unified : plain }

    func read() throws -> Data? { try item.read() }
    func write(_ data: Data) throws { try item.write(data) }
    func delete() throws { try item.delete() }
    func modifiedAt() throws -> Date? { try item.modifiedAt() }
    func serviceHasItem() throws -> Bool { try item.serviceHasItem() }
}

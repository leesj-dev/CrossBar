import Foundation
import os

/// The one entry point for reading and changing which account each app on this Mac is signed in to. The
/// app, the command line tool and later the server all go through it. One change runs at a time across every
/// process, and each touches exactly one app.
///
/// CrossBar saves the sign-ins it sees and the one a change replaces, so it can put back any account that
/// was signed in on this Mac before. It never signs in without the user.
public final class SeatController: Sendable {
    private let adapters: [any SeatAdapter]
    private let browser: any BrowserSignIn
    private let lockFile: URL
    private let lockWait: Duration
    private let journal: ChangeJournal
    /// What a failed change left behind, and who was signed in right after it. The journal keeps it for the
    /// next launch.
    private let failures = OSAllocatedUnfairLock<[SeatApp: (problem: String, current: Set<AccountKey>)]>(initialState: [:])

    public init(
        adapters: [any SeatAdapter], browser: any BrowserSignIn = NoBrowserSignIn(), lockFile: URL,
        lockWait: Duration = .seconds(5)
    ) {
        self.adapters = adapters
        self.browser = browser
        self.lockFile = lockFile
        self.lockWait = lockWait
        journal = ChangeJournal(beside: lockFile)
    }

    // MARK: Reading

    /// Every app, in a fixed order. Only reads; see `capture`.
    public func states() async -> [SeatState] {
        var states: [SeatState] = []
        for adapter in adapters { states.append(withFailure(await adapter.inspect())) }
        return states
    }

    public func state(of app: SeatApp) async -> SeatState? {
        guard let adapter = adapter(app) else { return nil }
        return withFailure(await adapter.inspect())
    }

    public func plan(_ app: SeatApp, to account: AccountKey) async -> ChangePlan {
        guard let adapter = adapter(app) else {
            return ChangePlan(app: app, account: account, effect: .immediate, refusal: unsupported(app).message)
        }
        var plan = await adapter.plan(account)
        // Read again only for an app a failed change left something behind in.
        if !plan.isCurrent, failures.withLock({ $0[app] != nil }), let problem = await state(of: app)?.problem {
            plan.refusal = problem
        }
        return plan
    }

    /// The address of an account, when the app's sign-in or its saved copy names one. For the screen only.
    public func address(of account: AccountKey, in app: SeatApp) async -> String? {
        await adapter(app)?.address(of: account)
    }

    // MARK: Writing

    /// Finishes or undoes what an earlier run of CrossBar left halfway. It has to run at launch before anything
    /// is saved or moved, and quits and opens no app. The result holds the apps whose sign-in stays in doubt.
    @discardableResult
    public func recover() async -> [SeatApp: String] {
        var problems: [SeatApp: String] = [:]
        for adapter in adapters {
            guard let lock = try? await ChangeLock.acquire(lockFile, waiting: lockWait) else { return problems }
            problems[adapter.app] = await settle(adapter)
            withExtendedLifetime(lock) {}
        }
        return problems
    }

    /// Settles a change that was cut short, and returns why the app's sign-in is still in doubt. Until it isn't,
    /// the sign-in is neither saved nor replaced. The caller holds the lock, so no change is under way.
    private func settle(_ adapter: any SeatAdapter) async -> String? {
        let app = adapter.app
        do {
            // With no entry nothing is in doubt any more, as when the user has deleted a damaged record.
            if let change = try journal.entry(app) {
                try await adapter.recover(change)
                try journal.clear(app)
            }
            failures.withLock { $0[app] = nil }
            return nil
        } catch {
            let problem = reason(error)
            let current = await adapter.inspect().current
            failures.withLock { $0[app] = (problem, current) }
            return problem
        }
    }

    /// Saves every app's current sign-in. Tokens are renewed while CrossBar isn't looking, so this has to run
    /// regularly for the copies to keep working. It does nothing while a change is under way. The result
    /// holds what could not be saved, and why.
    @discardableResult
    public func capture() async -> [SeatApp: String] {
        var failed: [SeatApp: String] = [:]
        for adapter in adapters {
            // One app at a time, so a change never waits for all of them.
            guard let lock = try? ChangeLock.acquire(lockFile) else { return failed }
            if let problem = await settle(adapter) {
                failed[adapter.app] = problem
            } else {
                do { try await adapter.capture() } catch { failed[adapter.app] = reason(error) }
            }
            withExtendedLifetime(lock) {}
        }
        return failed
    }

    /// Signs one app in as `account`, saving the sign-in it replaces first. A failure puts the previous one
    /// back; when that fails too, the app's `problem` says so.
    ///
    /// With `endingAtMost`, an app that has to quit is left alone when more sessions than that are running in it
    /// by now, and `SessionsRunning` is thrown.
    @discardableResult
    public func change(_ app: SeatApp, to account: AccountKey, endingAtMost sessions: Int? = nil) async throws -> SeatState {
        let state = try await write(app, account) { adapter in
            let plan = await adapter.plan(account)
            if let refusal = plan.refusal { throw SeatError(refusal) }
            if let sessions, plan.effect == .restartsApp, plan.runningSessions > sessions { throw SessionsRunning(plan: plan) }
            return try await adapter.change(to: account)
        }
        failures.withLock { $0[app] = nil }
        return state
    }

    /// Opens `app` on its own sign-in screen for an account it has no working copy for. It is signed out on this
    /// Mac only, so changing to the previous account puts that one back.
    public func beginSignIn(_ app: SeatApp, _ account: AccountKey) async throws {
        try await write(app, account) { try await $0.beginSignIn(account) }
    }

    /// Has the user sign in to `account` in the browser and returns that sign-in, which `adopt` then puts in
    /// place. The app keeps the one it has, and nothing is locked while the browser is open. Throws for another
    /// account's, without naming it, because the text also goes to the log. `email` is a guess to fill in when no sign-in names the address.
    public func signInWithBrowser(_ app: SeatApp, to account: AccountKey, email: String? = nil) async throws -> NewSignIn {
        try await write(app, account) { try await $0.prepareSignIn(account) }
        try Task.checkCancellation()
        let address = await address(of: account, in: app) ?? email
        let signIn = try await browser.signIn(to: app, email: address)
        guard signIn.account == account else {
            // The same address can belong to more than one organization.
            let isSameAddress = signIn.email != nil && signIn.email?.lowercased() == address?.lowercased()
            throw SeatError(isSameAddress
                ? "You signed in to a different organization. Try again." : "You signed in with a different account. Try again.")
        }
        return signIn
    }

    /// Puts a sign-in from the browser in place, as `change` does with a saved one.
    @discardableResult
    public func adopt(_ signIn: NewSignIn, mayQuit: Bool) async throws -> SeatState {
        // The user would have to sign in again, so a save or a change that is under way is waited for longer.
        let state = try await write(signIn.app, signIn.account, waiting: lockWait * 12) {
            try await $0.adopt(signIn, mayQuit: mayQuit)
        }
        failures.withLock { $0[signIn.app] = nil }
        return state
    }

    /// Clears what a browser sign-in left when CrossBar ended in the middle of it. For the launch: a sign-in
    /// that is under way would be cleared too.
    public func clearLeftoverSignIns() async { await browser.clearLeftovers() }

    private func write<Value: Sendable>(
        _ app: SeatApp, _ account: AccountKey, waiting: Duration? = nil,
        _ body: @escaping @Sendable (any SeatAdapter) async throws -> Value
    ) async throws -> Value {
        guard let adapter = adapter(app) else { throw unsupported(app) }
        guard let lock = try await ChangeLock.acquire(lockFile, waiting: waiting ?? lockWait) else {
            throw SeatError("Another account is being changed. Wait a moment, then try again.")
        }
        // Its own task: a caller that goes away must not stop a change halfway.
        return try await Task { () -> Result<Value, any Error> in
            defer { withExtendedLifetime(lock) {} }
            if let problem = await settle(adapter) { return .failure(SeatError(problem)) }
            do {
                let value = try await body(adapter)
                // An entry that can't be removed is settled by the next save.
                try? journal.clear(app)
                return .success(value)
            } catch {
                if let error = error as? SeatError, error.leftChanged {
                    let current = await adapter.inspect().current
                    failures.withLock { $0[app] = (error.message, current) }
                    try? journal.markNotPutBack(app, target: account, now: Date())
                } else {
                    try? journal.clear(app)
                }
                return .failure(error)
            }
        }.value.get()
    }

    // MARK: Helpers

    private func adapter(_ app: SeatApp) -> (any SeatAdapter)? { adapters.first { $0.app == app } }

    private func unsupported(_ app: SeatApp) -> SeatError {
        SeatError("CrossBar can't change the account in \(app.displayName).")
    }

    /// Adds what a failed change left behind, until the user has signed in to the app again.
    private func withFailure(_ state: SeatState) -> SeatState {
        let problem = failures.withLock { failures -> String? in
            guard let failure = failures[state.app] else { return nil }
            if !state.current.isEmpty, state.current != failure.current {
                failures[state.app] = nil
                return nil
            }
            return failure.problem
        }
        guard let problem else { return state }
        var state = state
        state.problem = problem
        return state
    }
}

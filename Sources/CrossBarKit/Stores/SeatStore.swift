import CrossBarSeats
import Foundation
import Observation

/// Which account each app on this Mac is signed in to, and the changes between them. Everything goes through
/// `SeatController`, which works off the main actor. The store outlives the panel, so a change goes on and
/// shows as running when the panel is closed and opened again.
@MainActor
@Observable
final class SeatStore {
    /// A sign-in the user still has to finish: in the browser, with the app as it was, or on the app's own
    /// sign-in screen, with the app signed out.
    struct PendingSignIn: Equatable {
        let account: AccountKey
        /// Who cancelling puts back into an app that was signed out.
        fileprivate var previous: AccountKey?
        fileprivate let id = UUID()
    }

    /// In a fixed order. Empty until the first read.
    private(set) var states: [SeatState] = []
    /// The app whose account is being changed, or that is being opened to sign in. Only one at a time.
    private(set) var busy: SeatApp?
    /// The account the busy app is going to.
    private(set) var busyAccount: AccountKey?
    /// Why each app's last change failed, until its next one.
    private(set) var failures: [SeatApp: String] = [:]
    /// Kept here rather than in a view, because the panel closes while the user signs in.
    private(set) var pendingSignIns: [SeatApp: PendingSignIn] = [:]
    /// What changing to each account an app has a saved sign-in for would do. Only as fresh as the last
    /// `refreshPlans`, so a change looks again.
    private(set) var plans: [SeatApp: [AccountKey: ChangePlan]] = [:]
    /// The addresses of accounts that are only in an app, for the screen. They stay in memory: `states` is
    /// published, and an address must not be.
    private(set) var addresses: [AccountKey: String] = [:]

    var isBusy: Bool { busy != nil }

    @ObservationIgnored private let controller: SeatController
    @ObservationIgnored private let keys: AccountKeyStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let captureInterval: Duration
    /// Moves the saved sign-ins of earlier versions. It runs once, before the apps are first looked at and
    /// after a change that was cut short has been settled.
    @ObservationIgnored private let prepare: @Sendable () async -> Void
    @ObservationIgnored private var preparation: Task<Void, Never>?
    @ObservationIgnored private var captureLoop: Task<Void, Never>?
    @ObservationIgnored private var captureFailures: [SeatApp: String] = [:]
    /// Reads can overlap and end out of order, and the later one has the newer state.
    @ObservationIgnored private var startedReads = 0
    @ObservationIgnored private var shownRead = 0
    @ObservationIgnored private var changes = 0
    @ObservationIgnored private var lastChanged: SeatApp?
    @ObservationIgnored private var planning: Task<Void, Never>?
    /// The sign-in the browser is open for. One at a time.
    @ObservationIgnored private var browserSignIn: (app: SeatApp, task: Task<Void, Never>)?
    @ObservationIgnored private var addressLookup: Task<Void, Never>?
    @ObservationIgnored private var lookedUp: Set<AddressSource> = []
    /// Called when the apps were read again or the change under way began or ended.
    @ObservationIgnored var didChange: (@MainActor () -> Void)?
    /// Set when CrossBar was asked to quit during a change, and called once that has ended.
    @ObservationIgnored private var quit: (@MainActor () -> Void)?

    init(
        controller: SeatController, keys: AccountKeyStore, defaults: UserDefaults,
        captureInterval: Duration = .seconds(300), prepare: @escaping @Sendable () async -> Void = {}
    ) {
        self.controller = controller
        self.keys = keys
        self.defaults = defaults
        self.captureInterval = captureInterval
        self.prepare = prepare
    }

    // MARK: Reading

    func state(of app: SeatApp) -> SeatState? { states.first { $0.app == app } }

    /// The apps signed in to the account of this card, whether or not they were used lately.
    func apps(using cardID: String) -> [SeatAppMark] {
        guard let account = keys.keys[cardID] else { return [] }
        let signedIn = states.filter {
            $0.presence != .notInstalled && $0.app.provider == account.provider && !$0.current.isEmpty
        }
        let here = signedIn.filter { $0.current.contains(account) }.map(\.app)
        guard !here.isEmpty else { return [] }
        if Set(signedIn.map(\.current)).count == 1 { return [.mac(here)] }
        return here.map(SeatAppMark.app)
    }

    func refresh() async {
        await prepared()
        startedReads += 1
        let read = startedReads
        let changesBefore = changes
        let busyBefore = busy
        let found = await controller.states()
        // A change replaces files one by one, so what a read saw of that app in the meantime can be half done.
        guard read > shownRead else { return }
        shownRead = read
        let unsettled = busyBefore ?? (changes != changesBefore ? lastChanged : nil)
        show(found.map { $0.app == unsettled ? state(of: $0.app) ?? $0 : $0 }, unsettled: unsettled)
    }

    /// Rereads the apps and what each change would do, for the menus that say so before anything is chosen.
    func refreshPlans() async {
        let task = planning ?? Task {
            await refresh()
            var next: [SeatApp: [AccountKey: ChangePlan]] = [:]
            for state in states {
                for account in state.ready.subtracting(state.current) {
                    next[state.app, default: [:]][account] = await controller.plan(state.app, to: account)
                }
            }
            planning = nil
            // What was read during a change is about an app that was half changed.
            if !isBusy, next != plans { plans = next }
        }
        planning = task
        await task.value
    }

    /// Saves the sign-ins the apps hold now, so the tokens they renewed since are the ones a later change
    /// puts back.
    func capture() async {
        await prepared()
        guard !isBusy else { return }
        let failed = await controller.capture()
        for (app, reason) in failed where captureFailures[app] != reason {
            AppLog.warn(.auth, "\(app.displayName)'s current sign-in was not saved: \(reason)")
        }
        captureFailures = failed
        await refresh()
    }

    /// Reads now and then saves regularly, because apps renew their tokens whether or not the panel is opened.
    func start() {
        guard captureLoop == nil else { return }
        captureLoop = Task { [weak self, captureInterval] in
            await self?.refresh()
            while !Task.isCancelled {
                await self?.capture()
                try? await Task.sleep(for: captureInterval)
            }
        }
    }

    func stop() {
        captureLoop?.cancel()
        captureLoop = nil
    }

    // MARK: Changing

    private static let otherChange = "Another account is being changed. Wait a moment, then try again."

    func plan(_ app: SeatApp, to account: AccountKey) async -> ChangePlan {
        await prepared()
        return await controller.plan(app, to: account)
    }

    /// Changes one app and returns why that failed, or nil when it is done.
    @discardableResult
    func change(_ app: SeatApp, to account: AccountKey) async -> String? {
        let controller = controller
        // Choosing an account is giving up on signing in to another one.
        while !isBusy, browserSignIn?.app == app { await endBrowserSignIn() }
        do {
            try await apply(app, account) { try await controller.change(app, to: account) }
        } catch {
            AppLog.error(.auth, "\(app.displayName) could not be changed to \(logName(account)): \(Self.logText(error))")
            await refresh()
            return error.localizedDescription
        }
        return nil
    }

    enum PhoneChange: Equatable, Sendable {
        case done
        case needsConfirmation(ChangePlan)
        case failed(String)
    }

    /// Changes one app for a phone. An app that has to quit is confirmed there first, with the number of sessions
    /// that would end; `confirmedSessions` is what the user agreed to.
    func changeForPhone(_ app: SeatApp, to account: AccountKey, confirmedSessions: Int?) async -> PhoneChange {
        func failed(_ message: String) -> PhoneChange { .failed(SeatsReport.withoutAddresses(message)) }
        let signingIn = "Someone is signing in to \(app.displayName) on this Mac."
        guard account.provider == app.provider else { return failed("\(app.displayName) can't use this account.") }
        guard !isBusy else { return failed(Self.otherChange) }
        // A change would give up that sign-in.
        guard pendingSignIns[app] == nil else { return failed(signingIn) }
        let plan = await plan(app, to: account)
        if let refusal = plan.refusal { return failed(refusal) }
        if plan.isCurrent {
            await refresh()
            return .done
        }
        if plan.effect == .restartsApp, confirmedSessions.map({ plan.runningSessions > $0 }) ?? true {
            return .needsConfirmation(plan)
        }
        // One can have begun meanwhile.
        guard pendingSignIns[app] == nil else { return failed(signingIn) }
        do {
            try await apply(app, account) { [controller] in
                try await controller.change(app, to: account, endingAtMost: confirmedSessions ?? 0)
            }
            return .done
        } catch let error as SessionsRunning {
            // The phone asks again, so there is nothing to tell the user of this Mac.
            failures[app] = nil
            return .needsConfirmation(error.plan)
        } catch {
            AppLog.error(.auth, "\(app.displayName) could not be changed to \(logName(account)) from a phone: \(Self.logText(error))")
            await refresh()
            return failed(error.localizedDescription)
        }
    }

    private func apply(_ app: SeatApp, _ account: AccountKey, _ body: @escaping @Sendable () async throws -> SeatState) async throws {
        let state = try await whileBusy(app, account, body)
        AppLog.info(.auth, "\(app.displayName) changed to \(logName(account))")
        show(states.map { $0.app == app ? state : $0 })
        await refresh()
    }

    // MARK: Signing in

    /// Has the user sign an app in to an account, in the browser or on the app's own screen. It returns once
    /// that is up to them. `email` is filled in for them, and with `mayQuit` the app may quit when the browser
    /// is done.
    func beginSignIn(_ app: SeatApp, _ account: AccountKey, email: String? = nil, mayQuit: Bool = false) async throws {
        try requireIdle()
        // Another one can have started while the first was ending. The last one asked for stays.
        while browserSignIn != nil { await endBrowserSignIn() }
        guard !app.signsInWithBrowser else {
            try requireIdle()
            return startBrowserSignIn(app, account, email: email, mayQuit: mayQuit)
        }
        let controller = controller
        // An earlier sign-in that is still open has signed the app out, and only it knows who was there before.
        await refresh()
        let earlier = pendingSignIns[app]
        do {
            let previous = try await whileBusy(app, account) {
                let previous = await controller.state(of: app)?.current.first
                try await controller.beginSignIn(app, account)
                return previous
            }
            pendingSignIns[app] = PendingSignIn(account: account, previous: previous ?? earlier?.previous)
            AppLog.info(.auth, "\(app.displayName) sign-in started for \(logName(account))")
            await refresh()
        } catch {
            AppLog.error(.auth, "\(app.displayName) sign-in could not start: \(Self.logText(error))")
            await refresh()
            throw error
        }
    }

    /// Waits for the browser without being busy, so the other apps can be changed meanwhile. A task of its own,
    /// because the panel closes as the browser comes to the front.
    private func startBrowserSignIn(_ app: SeatApp, _ account: AccountKey, email: String?, mayQuit: Bool) {
        let pending = PendingSignIn(account: account)
        pendingSignIns[app] = pending
        failures[app] = nil
        AppLog.info(.auth, "\(app.displayName) sign-in started in the browser for \(logName(account))")
        browserSignIn = (app, Task { [controller] in
            defer { quitIfIdle() }
            do {
                await prepared()
                let signIn = try await controller.signInWithBrowser(app, to: account, email: email)
                // Another app can be changing just now.
                while isBusy { try await Task.sleep(for: .milliseconds(100)) }
                try Task.checkCancellation()
                // From here on it is a change, which can't be given up halfway.
                browserSignIn = nil
                try await apply(app, account) { try await controller.adopt(signIn, mayQuit: mayQuit) }
            } catch {
                browserSignIn = nil
                if pendingSignIns[app]?.id == pending.id { pendingSignIns[app] = nil }
                guard !Task.isCancelled else {
                    AppLog.info(.auth, "\(app.displayName) sign-in in the browser was cancelled")
                    return
                }
                AppLog.error(.auth, "\(app.displayName) sign-in in the browser failed: \(Self.logText(error))")
                failures[app] = error.localizedDescription
                await refresh()
            }
        })
    }

    /// Returns once the program that waits for the browser has ended and nothing of the sign-in is left. Only the
    /// one that is under way now is ended, not one that starts right after it.
    private func endBrowserSignIn() async {
        guard let running = browserSignIn else { return }
        pendingSignIns[running.app] = nil
        running.task.cancel()
        await running.task.value
    }

    /// Leaves the app as it was before the sign-in began.
    func cancelSignIn(to app: SeatApp) async {
        guard let pending = pendingSignIns[app] else { return }
        if browserSignIn?.app == app { return await endBrowserSignIn() }
        // The user may have signed in since the last look.
        await refresh()
        guard pendingSignIns[app]?.id == pending.id, !isBusy else { return }
        if let previous = pending.previous {
            await change(app, to: previous)
        } else {
            pendingSignIns[app] = nil
        }
    }

    /// The user has read why the last change failed.
    func dismissFailure(of app: SeatApp) { failures[app] = nil }

    /// Whether the Claude app is on this Mac and still has to be signed in to `identity` once before it can
    /// be changed to it.
    func claudeAppNeedsSignIn(to identity: String) async -> Bool {
        await refresh()
        guard let state = state(of: .claudeApp), state.presence != .notInstalled else { return false }
        return !state.ready.contains(SeatApp.claudeApp.key(identity))
    }

    /// Opens the Claude app on its sign-in screen for `identity`.
    func openClaudeAppSignIn(for identity: String) async throws {
        try await beginSignIn(.claudeApp, SeatApp.claudeApp.key(identity))
    }

    /// Holds quitting back while a change is under way, which would otherwise leave an app closed or its sign-in
    /// half replaced. A sign-in in the browser is given up, and waited for until nothing of it is left. No other
    /// change starts meanwhile. False when there is nothing to wait for.
    func holdQuit(until ended: @escaping @MainActor () -> Void) -> Bool {
        guard isBusy || browserSignIn != nil else { return false }
        if quit == nil { quit = ended }
        browserSignIn?.task.cancel()
        return true
    }

    private func quitIfIdle() { if !isBusy, browserSignIn == nil { quit?() } }

    private func requireIdle() throws {
        guard !isBusy else { throw SeatError(Self.otherChange) }
        guard quit == nil else { throw SeatError("CrossBar is quitting.") }
    }

    /// Runs `body` as the one change under way. It is a task of its own, because a view that goes away
    /// cancels its tasks and a change must not end with it.
    private func whileBusy<Value: Sendable>(
        _ app: SeatApp, _ account: AccountKey, _ body: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try requireIdle()
        busy = app
        busyAccount = account
        lastChanged = app
        changes += 1
        failures[app] = nil
        let pending = pendingSignIns[app]
        pendingSignIns[app] = nil
        didChange?()
        defer {
            busy = nil
            busyAccount = nil
            didChange?()
            quitIfIdle()
        }
        await prepared()
        do {
            return try await Task { try await body() }.value
        } catch {
            failures[app] = error.localizedDescription
            // The app can still be on its sign-in screen, and only this knows who was signed in before.
            pendingSignIns[app] = pending
            throw error
        }
    }

    // MARK: Command line

    /// Does what the command line tool asked, and answers with the state after it.
    func answer(_ request: SeatsRequest) async -> SeatsReply {
        switch request {
        case .state:
            await refresh()
            return reply()
        case .use(let app, let account, let endsSessions):
            return await use(app, account, endsSessions: endsSessions)
        case .useEverywhere(let kind, let account):
            return await useEverywhere(kind, account)
        }
    }

    private func use(_ app: SeatApp, _ account: AccountKey, endsSessions: Bool) async -> SeatsReply {
        guard !isBusy else { return reply(error: Self.otherChange) }
        let plan = await plan(app, to: account)
        if plan.isCurrent, plan.refusal == nil {
            await refresh()
            return reply(.alreadyActive)
        }
        if plan.refusal == nil, plan.runningSessions > 0, !endsSessions {
            await refresh()
            let sessions = plan.runningSessions == 1 ? "1 Code session" : "\(plan.runningSessions) Code sessions"
            return reply(error: "\(app.displayName) has to quit and reopen, which ends \(sessions) running in it. Add --yes to go ahead.")
        }
        if let failure = await change(app, to: account) { return reply(error: failure) }
        return reply(.changed)
    }

    /// An app that refuses doesn't hold up the others, and an app with no saved sign-in for the account keeps
    /// the one it has.
    private func useEverywhere(_ kind: SignInKind, _ account: AccountKey) async -> SeatsReply {
        guard !isBusy else { return reply(error: Self.otherChange) }
        await refresh()
        let apps = kind.apps.filter { state(of: $0)?.ready.contains(account) == true }
        guard !apps.isEmpty else {
            let places = kind.apps.map(\.displayName).joined(separator: " or ")
            return reply(error: "You haven't signed in to this account on this Mac. Sign in to it in \(places).")
        }
        var changed: [SeatApp] = []
        var failed: [(app: SeatApp, reason: String)] = []
        for app in apps where state(of: app)?.current.contains(account) != true {
            if let reason = await change(app, to: account) { failed.append((app, reason)) } else { changed.append(app) }
        }
        guard !failed.isEmpty else { return reply(changed.isEmpty ? .alreadyActive : .changed) }
        let reasons = failed.map(\.reason).joined(separator: " ")
        guard let first = changed.first else { return reply(error: reasons) }
        return reply(error: "\(first.displayName) changed to this account, but \(failed[0].app.displayName) did not. \(reasons)")
    }

    private func reply(_ outcome: SeatsReply.Outcome? = nil, error: String? = nil) -> SeatsReply {
        SeatsReply(report: SeatsReport(savedAt: Date(), states: states), outcome: outcome, error: error)
    }

    // MARK: Helpers

    private func prepared() async {
        let task = preparation ?? Task { [prepare, controller] in
            for (app, reason) in await controller.recover() {
                AppLog.warn(.auth, "\(app.displayName)'s sign-in is in doubt after a change that was cut short: \(reason)")
            }
            await prepare()
            await controller.clearLeftoverSignIns()
        }
        preparation = task
        await task.value
    }

    /// Published too, for the command line tool to show while the app is closed.
    private func show(_ next: [SeatState], unsettled: SeatApp? = nil) {
        if next != states { states = next }
        // An app that was signed out for its sign-in screen names someone again once they have signed in.
        for state in next where !state.current.isEmpty && !state.app.signsInWithBrowser && state.app != unsettled {
            pendingSignIns[state.app] = nil
        }
        SeatsReport(savedAt: Date(), states: next).publish(in: defaults)
        didChange?()
        lookUpAddresses()
    }

    private struct AddressSource: Hashable {
        let app: SeatApp
        let account: AccountKey
        /// The app's own sign-in can name an address that a copy lacks.
        let isCurrent: Bool
    }

    /// Finds the addresses of the accounts CrossBar has no name for. Each source is asked once, and nothing
    /// waits for it: a copy is in the Keychain, which can ask the user.
    private func lookUpAddresses() {
        guard addressLookup == nil, !isBusy else { return }
        let named = Set(keys.keys.values)
        let sources = states.flatMap { state in
            state.ready.union(state.current).map { AddressSource(app: state.app, account: $0, isCurrent: state.current.contains($0)) }
        }.filter { !named.contains($0.account) && addresses[$0.account] == nil && lookedUp.insert($0).inserted }
        guard !sources.isEmpty else { return }
        addressLookup = Task { [controller] in
            for source in sources where addresses[source.account] == nil {
                guard let address = await controller.address(of: source.account, in: source.app), address.contains("@") else { continue }
                addresses[source.account] = address
            }
            addressLookup = nil
            // The apps can have changed meanwhile.
            lookUpAddresses()
        }
    }

    private static func logText(_ error: any Error) -> String {
        error.localizedDescription + ((error as? SeatError)?.cause.map { " (\($0))" } ?? "")
    }

    private func logName(_ account: AccountKey) -> String { keys.cardIDs(for: account).first ?? account.shortName }
}

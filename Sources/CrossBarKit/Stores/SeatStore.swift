import CrossBarSeats
import Foundation
import Observation

/// Which account each app on this Mac is signed in to, and the changes between them. Everything goes through
/// `SeatController`, which works off the main actor. The store outlives the panel, so a change goes on and
/// shows as running when the panel is closed and opened again.
@MainActor
@Observable
final class SeatStore {
    /// A sign-in the user still has to finish, in the app or in Terminal.
    struct PendingSignIn: Equatable {
        let account: AccountKey
        let step: SignInStep
        /// Who the app was signed in to when it started: anyone else there means it is over.
        fileprivate var before: Set<AccountKey>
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

    /// The apps signed in to any of these cards (a unified account's members), leaving out apps that aren't used.
    func apps(using cardIDs: [String]) -> [SeatApp] {
        let accounts = Set(cardIDs.compactMap { keys.keys[$0] })
        return states.filter { $0.presence == .inUse && !$0.current.isDisjoint(with: accounts) }.map(\.app)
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
        show(found.map { $0.app == unsettled ? state(of: $0.app) ?? $0 : $0 })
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

    private static let otherChange = "Another account change is running on this Mac. Wait for it to finish."

    func plan(_ app: SeatApp, to account: AccountKey) async -> ChangePlan {
        await prepared()
        return await controller.plan(app, to: account)
    }

    /// Changes one app and returns why that failed, or nil when it is done.
    @discardableResult
    func change(_ app: SeatApp, to account: AccountKey) async -> String? {
        let controller = controller
        do {
            let state = try await whileBusy(app, account) { try await controller.change(app, to: account) }
            AppLog.info(.auth, "\(app.displayName) changed to \(logName(account))")
            show(states.map { $0.app == app ? state : $0 })
        } catch {
            AppLog.error(.auth, "\(app.displayName) could not be changed to \(logName(account)): \(error.localizedDescription)")
            await refresh()
            return error.localizedDescription
        }
        await refresh()
        return nil
    }

    /// Starts signing an app in to an account, keeping the sign-in it has.
    func beginSignIn(_ app: SeatApp, _ account: AccountKey) async throws -> SignInStep {
        let controller = controller
        do {
            let before = state(of: app)?.current ?? []
            let step = try await whileBusy(app, account) { try await controller.beginSignIn(app, account) }
            pendingSignIns[app] = PendingSignIn(account: account, step: step, before: step == .appOpened ? [] : before)
            AppLog.info(.auth, "\(app.displayName) sign-in started for \(logName(account))")
            await refresh()
            return step
        } catch {
            AppLog.error(.auth, "\(app.displayName) sign-in could not start: \(error.localizedDescription)")
            await refresh()
            throw error
        }
    }

    /// The user has read why the last change failed.
    func dismissFailure(of app: SeatApp) { failures[app] = nil }

    func dismissSignIn(to app: SeatApp) { pendingSignIns[app] = nil }

    /// Whether the Claude app is on this Mac and still has to be signed in to `identity` once before it can
    /// be changed to it.
    func claudeAppNeedsSignIn(to identity: String) async -> Bool {
        await refresh()
        guard let state = state(of: .claudeApp), state.presence != .notInstalled else { return false }
        return !state.ready.contains(SeatApp.claudeApp.key(identity))
    }

    /// Opens the Claude app on its sign-in screen for `identity`.
    func openClaudeAppSignIn(for identity: String) async throws {
        _ = try await beginSignIn(.claudeApp, SeatApp.claudeApp.key(identity))
    }

    /// Holds quitting back while a change is under way, which would otherwise leave an app closed or its sign-in
    /// half replaced. No other change starts meanwhile. False when there is nothing to wait for.
    func holdQuit(until ended: @escaping @MainActor () -> Void) -> Bool {
        guard isBusy else { return false }
        if quit == nil { quit = ended }
        return true
    }

    /// Runs `body` as the one change under way. It is a task of its own, because a view that goes away
    /// cancels its tasks and a change must not end with it.
    private func whileBusy<Value: Sendable>(
        _ app: SeatApp, _ account: AccountKey, _ body: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        guard !isBusy else { throw SeatError(Self.otherChange) }
        guard quit == nil else { throw SeatError("CrossBar is quitting. Open it again, then try again.") }
        busy = app
        busyAccount = account
        lastChanged = app
        changes += 1
        failures[app] = nil
        pendingSignIns[app] = nil
        defer {
            busy = nil
            busyAccount = nil
            quit?()
        }
        await prepared()
        do {
            return try await Task { try await body() }.value
        } catch {
            failures[app] = error.localizedDescription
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
            let places = kind.apps.map(\.inSentence).joined(separator: " or ")
            return reply(error: "CrossBar has no saved sign-in for this account. Sign in to it once in \(places) on this Mac.")
        }
        var changed: [SeatApp] = []
        var failed: [(app: SeatApp, reason: String)] = []
        for app in apps where state(of: app)?.current.contains(account) != true {
            if let reason = await change(app, to: account) { failed.append((app, reason)) } else { changed.append(app) }
        }
        guard !failed.isEmpty else { return reply(changed.isEmpty ? .alreadyActive : .changed) }
        let reasons = failed.map(\.reason).joined(separator: " ")
        guard let first = changed.first else { return reply(error: reasons) }
        return reply(error: "\(first.displayName) changed to this account, but \(failed[0].app.inSentence) did not. \(reasons)")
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
        }
        preparation = task
        await task.value
    }

    /// Published too, for the command line tool to show while the app is closed.
    private func show(_ next: [SeatState]) {
        if next != states { states = next }
        for state in next {
            guard let pending = pendingSignIns[state.app], state.current != pending.before else { continue }
            if !state.current.isEmpty {
                pendingSignIns[state.app] = nil
            } else if state.problem == nil {
                // Signed out now, so whoever it shows next has signed in since, even the same account.
                pendingSignIns[state.app]?.before = []
            }
        }
        SeatsReport(savedAt: Date(), states: next).publish(in: defaults)
    }

    private func logName(_ account: AccountKey) -> String { keys.cardIDs(for: account).first ?? account.shortName }
}

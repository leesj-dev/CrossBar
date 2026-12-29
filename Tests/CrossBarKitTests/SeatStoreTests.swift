import CrossBarSeats
import os
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

/// An app whose account changes in memory.
final class FakeSeat: SeatAdapter {
    struct State {
        var presence = SeatPresence.inUse
        var current: Set<AccountKey> = []
        var saved: Set<AccountKey> = []
        var refusal: String?
        var failure: String?
        var problem: String?
        var runningSessions = 0
        var effect: SeatEffect?
        var effectAfterNextPlan: SeatEffect?
        var limits: [SessionLimit] = []
        /// Sessions that start right after somebody looked.
        var sessionsAfterNextPlan: Int?
        var captureFailure: String?
        var changes: [AccountKey] = []
        var signIns: [AccountKey] = []
        var adopted: [(account: AccountKey, mayQuit: Bool)] = []
        var addresses: [AccountKey: String] = [:]
        var captures = 0
        var inspections = 0
        /// Why a change that was cut short can't be settled.
        var doubt: String?
    }

    let app: SeatApp
    private let state: OSAllocatedUnfairLock<State>
    /// A change waits here when it is set.
    let gate: HeldResponse?

    init(_ app: SeatApp, current: AccountKey? = nil, saved: Set<AccountKey> = [], gate: HeldResponse? = nil) {
        self.app = app
        self.gate = gate
        state = OSAllocatedUnfairLock(initialState: State(current: Set([current].compactMap { $0 }), saved: saved))
    }

    var now: State { state.withLock { $0 } }
    func set(_ body: @Sendable (inout State) -> Void) { state.withLock { body(&$0) } }

    private func seen(_ state: State) -> SeatState {
        SeatState(app: app, presence: state.presence, current: state.current, ready: state.saved.union(state.current),
                  effect: state.effect ?? (app == .claudeCode ? .immediate : .restartsApp), problem: state.problem)
    }

    func inspect() async -> SeatState {
        seen(state.withLock { $0.inspections += 1; return $0 })
    }

    func capture() async throws {
        let failure = state.withLock { $0.captures += 1; return $0.captureFailure }
        if let failure { throw SeatError(failure) }
    }

    func recover(_ change: UnfinishedChange) async throws {
        if let doubt = now.doubt { throw SeatError(doubt) }
    }

    func plan(_ account: AccountKey) async -> ChangePlan {
        let state = state.withLock { state in
            defer {
                state.runningSessions = state.sessionsAfterNextPlan ?? state.runningSessions
                state.sessionsAfterNextPlan = nil
                state.effect = state.effectAfterNextPlan ?? state.effect
                state.effectAfterNextPlan = nil
            }
            return state
        }
        return ChangePlan(app: app, account: account, effect: seen(state).effect,
                          isCurrent: state.current.contains(account), refusal: state.refusal,
                          runningSessions: state.runningSessions)
    }

    func change(to account: AccountKey, ending limit: SessionLimit) async throws -> SeatState {
        if let gate {
            // Half done: the old sign-in is out and the new one is not in yet.
            state.withLock { $0.current = [] }
            await gate.hold()
        }
        return try state.withLock {
            if let failure = $0.failure { throw SeatError(failure, leftChanged: $0.doubt != nil) }
            $0.current = [account]
            $0.limits.append(limit)
            $0.changes.append(account)
            return seen($0)
        }
    }

    /// The app is signed out and open on its sign-in screen.
    func beginSignIn(_ account: AccountKey, ending limit: SessionLimit) async throws {
        try state.withLock {
            if let failure = $0.failure { throw SeatError(failure) }
            $0.signIns.append(account)
            $0.saved.formUnion($0.current)
            $0.current = []
            // It was quit for this.
            $0.runningSessions = 0
        }
    }

    func prepareSignIn(_ account: AccountKey) async throws {
        try state.withLock {
            if let refusal = $0.refusal { throw SeatError(refusal) }
            $0.signIns.append(account)
        }
    }

    func adopt(_ signIn: NewSignIn, mayQuit: Bool) async throws -> SeatState {
        state.withLock { $0.adopted.append((signIn.account, mayQuit)) }
        return try await change(to: signIn.account, ending: .none)
    }

    func address(of account: AccountKey) async -> String? { now.addresses[account] }
}

/// A browser somebody signs in with when the test says so. Nothing is opened.
final class FakeBrowser: BrowserSignIn {
    struct State {
        var emails: [String?] = []
        var open: SeatApp?
        /// How often it was closed, by an answer or by giving up.
        var closed = 0
        var clearings = 0
        var answer: Result<NewSignIn, any Error>?
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    var now: State { state.withLockUnchecked { $0 } }

    func answer(_ result: Result<NewSignIn, any Error>) { state.withLockUnchecked { $0.answer = result } }

    /// Signs in to an account by the identity its key is made of.
    func signIn(_ app: SeatApp, _ identity: String, email: String? = nil) {
        answer(.success(NewSignIn(app: app, identity: identity, payload: Data(), email: email)))
    }

    func signIn(to app: SeatApp, email: String?) async throws -> NewSignIn {
        state.withLockUnchecked {
            $0.emails.append(email)
            $0.open = app
            $0.answer = nil
        }
        defer {
            state.withLockUnchecked {
                $0.open = nil
                $0.closed += 1
            }
        }
        while true {
            if let answer = now.answer { return try answer.get() }
            do {
                try await Task.sleep(for: .milliseconds(2))
            } catch {
                // The program needs a moment to end.
                await Task { try? await Task.sleep(for: .milliseconds(30)) }.value
                throw error
            }
        }
    }

    func clearLeftovers() async { state.withLockUnchecked { $0.clearings += 1 } }
}

@MainActor
final class SeatStoreTests: XCTestCase {
    private let a = AccountKey(provider: "claude", identity: "acct-a/org-a")
    private let b = AccountKey(provider: "claude", identity: "acct-b/org-b")
    private let c = AccountKey(provider: "codex", identity: "id/c@example.com")
    private var home: TemporaryHome!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        home = TemporaryHome()
        defaults = isolatedDefaults()
    }

    private func makeStore(
        _ seats: [FakeSeat], browser: FakeBrowser = FakeBrowser(), captureInterval: Duration = .seconds(300),
        prepare: @escaping @Sendable () async -> Void = {}
    ) -> SeatStore {
        SeatStore(
            controller: SeatController(
                adapters: seats, browser: browser, lockFile: home.url.appendingPathComponent("SignIns/.lock"),
                lockWait: .milliseconds(200)),
            keys: AccountKeyStore(defaults: defaults), defaults: defaults, captureInterval: captureInterval, prepare: prepare)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }

    func testWindowKeepsTheConfirmedCount() async {
        for signIn in [false, true] {
            let app = FakeSeat(.claudeApp, current: a, saved: [a, b])
            app.set { $0.runningSessions = 2 }
            let store = makeStore([app])
            let question = SeatChangeQuestion(app: .claudeApp, account: b, isSignIn: signIn, sessions: 1)
            await SeatChangeFlow().confirm(question, in: store)
            XCTAssertEqual(app.now.changes, [])
            XCTAssertEqual(app.now.signIns, [])
            XCTAssertTrue(store.failures[.claudeApp]?.contains("Try again") == true)
        }
    }

    func testWindowDoesNotQuitAnAppOpenedAfterThePlan() async {
        for action in [SeatChoice.Action.signIn, .change] {
            let app = FakeSeat(.claudeApp, current: a, saved: [a, b])
            app.set { $0.effect = .immediate; $0.effectAfterNextPlan = .restartsApp }
            let store = makeStore([app])
            let choice = SeatChoice(key: b, title: "Work", detail: "", action: action)
            await SeatChangeFlow().choose(choice, for: .claudeApp, in: store)
            XCTAssertTrue(store.failures[.claudeApp]?.contains("opened") == true)
            XCTAssertEqual(app.now.changes, [])
            XCTAssertEqual(app.now.signIns, [])
        }
    }

    func testCancellingASignInEndsNoSessions() async throws {
        let app = FakeSeat(.claudeApp, current: a, saved: [a])
        let store = makeStore([app])
        try await store.beginSignIn(.claudeApp, b, ending: .upTo(0))
        app.set { $0.runningSessions = 1 }
        await store.cancelSignIn(to: .claudeApp)
        XCTAssertEqual(app.now.changes, [])
        XCTAssertNotNil(store.failures[.claudeApp])
        // Choosing the account asks about them first.
        await store.change(.claudeApp, to: a, ending: .upTo(1))
        XCTAssertEqual(app.now.changes, [a])
        XCTAssertNil(store.pendingSignIns[.claudeApp])
    }

    func testCLIRetriesAnUnfinishedChange() async {
        for request in [SeatsRequest.use(.claudeApp, b, endsSessions: false), .useEverywhere(.claude, b)] {
            let app = FakeSeat(.claudeApp, current: a, saved: [a, b])
            let store = makeStore([app])
            app.set { $0.failure = "Failed"; $0.doubt = "Quit Claude first." }
            await store.change(.claudeApp, to: b, ending: .upTo(0))
            app.set { $0.failure = nil; $0.doubt = nil }
            let reply = await store.answer(request)
            XCTAssertEqual(reply.outcome, .changed)
            XCTAssertEqual(app.now.changes, [b])
        }
    }

    func testCLIAndPhoneRejectAppOpenedAfterPlan() async {
        for yes in [false, true] {
            let app = FakeSeat(.codex, saved: [c])
            app.set { $0.effect = .immediate; $0.effectAfterNextPlan = .restartsApp }
            let reply = await makeStore([app]).answer(.use(.codex, c, endsSessions: yes))
            XCTAssertTrue(reply.error?.contains("opened") == true)
            XCTAssertEqual(app.now.changes, [])
        }
        let app = FakeSeat(.codex, saved: [c])
        app.set { $0.effect = .immediate; $0.effectAfterNextPlan = .restartsApp }
        let result = await makeStore([app]).changeForPhone(.codex, to: c, confirmedSessions: nil)
        guard case .needsConfirmation(let plan) = result else { return XCTFail("Missing confirmation") }
        XCTAssertEqual(plan.runningSessions, 0)
    }

    func testCLIRestartWithZeroSessions() async {
        for request in [SeatsRequest.use(.codex, c, endsSessions: false), .useEverywhere(.codex, c)] {
            let app = FakeSeat(.codex, saved: [c])
            let reply = await makeStore([app]).answer(request)
            XCTAssertEqual(reply.outcome, .changed)
            XCTAssertEqual(app.now.limits, [.upTo(0)])
        }
    }

    func testCLIOnlyEndsSessionsCountedAtRequest() async {
        for yes in [false, true] {
            let app = FakeSeat(.claudeApp, current: a, saved: [a, b])
            app.set { $0.runningSessions = yes ? 1 : 0; $0.sessionsAfterNextPlan = 2 }
            let reply = await makeStore([app]).answer(.use(.claudeApp, b, endsSessions: yes))
            XCTAssertTrue(reply.error?.contains(yes ? "Try again" : "Add --yes") == true)
            XCTAssertEqual(app.now.changes, [])
        }
    }

    // MARK: Phones

    func testAPhoneChangesAnAppThatStaysOpenAtOnce() async {
        let code = FakeSeat(.claudeCode, current: a, saved: [a, b])
        let store = makeStore([code])
        var changes = 0
        store.didChange = { changes += 1 }

        let result = await store.changeForPhone(.claudeCode, to: b, confirmedSessions: nil)
        XCTAssertEqual(result, .done)
        XCTAssertEqual(store.state(of: .claudeCode)?.current, [b])
        XCTAssertGreaterThanOrEqual(changes, 3, "when it begins, when it ends and with the new state")

        let again = await store.changeForPhone(.claudeCode, to: b, confirmedSessions: nil)
        XCTAssertEqual(again, .done)
        XCTAssertEqual(code.now.changes, [b], "the account is in use already")
    }

    func testAPhoneConfirmsBeforeAnAppIsReopened() async {
        let app = FakeSeat(.claudeApp, current: a, saved: [a, b])
        app.set { $0.runningSessions = 2 }
        let store = makeStore([app])
        let plan = ChangePlan(app: .claudeApp, account: b, effect: .restartsApp, runningSessions: 2)
        for confirmed in [nil, 0, 1] {
            let result = await store.changeForPhone(.claudeApp, to: b, confirmedSessions: confirmed)
            XCTAssertEqual(result, .needsConfirmation(plan), "\(confirmed.map(String.init) ?? "nothing") confirmed")
        }
        XCTAssertEqual(app.now.changes, [])
        let result = await store.changeForPhone(.claudeApp, to: b, confirmedSessions: 2)
        XCTAssertEqual(result, .done)
        XCTAssertEqual(app.now.changes, [b])
    }

    func testAnAppWithoutSessionsIsStillConfirmed() async {
        let app = FakeSeat(.codex, current: AccountKey(provider: "codex", identity: "id/d"), saved: [c])
        let store = makeStore([app])
        guard case .needsConfirmation(let plan) = await store.changeForPhone(.codex, to: c, confirmedSessions: nil) else {
            return XCTFail("it quits the app")
        }
        XCTAssertEqual(plan.runningSessions, 0)
        let result = await store.changeForPhone(.codex, to: c, confirmedSessions: 0)
        XCTAssertEqual(result, .done)
    }

    func testASessionThatStartsAtTheLastMomentIsAskedAboutToo() async {
        let app = FakeSeat(.claudeApp, current: a, saved: [a, b])
        app.set { $0.sessionsAfterNextPlan = 1 }
        let store = makeStore([app])
        let result = await store.changeForPhone(.claudeApp, to: b, confirmedSessions: 0)
        XCTAssertEqual(result, .needsConfirmation(
            ChangePlan(app: .claudeApp, account: b, effect: .restartsApp, runningSessions: 1)))
        XCTAssertEqual(app.now.changes, [])
        XCTAssertEqual(store.failures, [:], "nothing failed on this Mac")
        XCTAssertNil(store.busy)
    }

    func testWhatAPhoneCanNotChange() async throws {
        let app = FakeSeat(.claudeApp, current: a, saved: [a, b]), gate = HeldResponse()
        let code = FakeSeat(.claudeCode, current: a, saved: [a, b], gate: gate)
        let store = makeStore([app, code])
        let wrong = await store.changeForPhone(.claudeApp, to: c, confirmedSessions: nil)
        XCTAssertEqual(wrong, .failed("Claude Desktop can't use this account."))

        app.set { $0.refusal = "Sign in as someone@example.com first." }
        let refused = await store.changeForPhone(.claudeApp, to: b, confirmedSessions: 0)
        XCTAssertEqual(refused, .failed("Sign in as an account first."))
        app.set { $0.refusal = nil; $0.failure = "someone@example.com stayed." }
        let failed = await store.changeForPhone(.claudeApp, to: b, confirmedSessions: 0)
        XCTAssertEqual(failed, .failed("an account stayed."))

        try await store.beginSignIn(.claudeCode, b, ending: .none)
        let signingIn = await store.changeForPhone(.claudeCode, to: b, confirmedSessions: nil)
        XCTAssertEqual(signingIn, .failed("Someone is signing in to Claude CLI on this Mac."))
        XCTAssertNotNil(store.pendingSignIns[.claudeCode], "the sign-in goes on")
        await store.cancelSignIn(to: .claudeCode)

        let running = Task { await store.change(.claudeCode, to: b, ending: .none) }
        await gate.waitUntilHeld()
        let busy = await store.changeForPhone(.claudeApp, to: b, confirmedSessions: 0)
        XCTAssertEqual(busy, .failed("Another account is being changed. Wait a moment, then try again."))
        await gate.release()
        _ = await running.value
    }

    // MARK: Changing

    func testAChangeTouchesOneAppAndShowsAtOnce() async {
        let app = FakeSeat(.claudeApp, current: a, saved: [a, b]), code = FakeSeat(.claudeCode, current: a, saved: [a, b])
        let store = makeStore([app, code])
        await store.refresh()

        let failure = await store.change(.claudeCode, to: b, ending: .none)

        XCTAssertNil(failure)
        XCTAssertEqual(store.state(of: .claudeCode)?.current, [b])
        XCTAssertEqual(store.state(of: .claudeApp)?.current, [a])
        XCTAssertEqual(app.now.changes, [])
        XCTAssertNil(store.busy)
    }

    func testOnlyOneChangeRunsAndItStaysBusyUntilItEnds() async throws {
        let gate = HeldResponse()
        let app = FakeSeat(.claudeApp, current: a, saved: [a, b], gate: gate)
        let code = FakeSeat(.claudeCode, current: a, saved: [a, b])
        let store = makeStore([app, code])
        await store.refresh()

        // The view that started it goes away with the panel.
        let view = Task { await store.change(.claudeApp, to: b, ending: .upTo(0)) }
        await gate.waitUntilHeld()
        view.cancel()
        XCTAssertEqual(store.busy?.app, .claudeApp)

        let refused = await store.change(.claudeCode, to: b, ending: .none)
        XCTAssertNotNil(refused)
        XCTAssertEqual(store.busy?.app, .claudeApp)
        XCTAssertNil(store.failures[.claudeCode], "nothing was tried there")
        await store.refresh()
        XCTAssertEqual(store.state(of: .claudeApp)?.current, [a], "a half-done change must not show")

        await gate.release()
        let failure = await view.value
        XCTAssertNil(failure)
        XCTAssertNil(store.busy)
        XCTAssertEqual(store.state(of: .claudeApp)?.current, [b])
        XCTAssertEqual(code.now.changes, [])
    }

    func testAFailureStaysWithItsAppUntilTheNextChange() async {
        let app = FakeSeat(.claudeApp, current: a, saved: [a, b]), code = FakeSeat(.claudeCode, current: a, saved: [a, b])
        let store = makeStore([app, code])
        app.set { $0.failure = "Claude stayed open." }

        let failure = await store.change(.claudeApp, to: b, ending: .upTo(0))
        XCTAssertEqual(failure, "Claude stayed open.")
        await store.change(.claudeCode, to: b, ending: .none)
        await store.refresh()
        XCTAssertEqual(store.failures, [.claudeApp: "Claude stayed open."])

        app.set { $0.failure = nil }
        await store.change(.claudeApp, to: b, ending: .upTo(0))
        XCTAssertEqual(store.failures, [:])
    }

    func testAnUnresolvedProblemIsSettledBeforeTheMigrationOfTheNextLaunch() async {
        let app = FakeSeat(.claudeApp, current: a, saved: [a, b])
        app.set { $0.failure = "It could not be put back."; $0.doubt = "Quit Claude first." }
        await makeStore([app]).change(.claudeApp, to: b, ending: .upTo(0))

        // CrossBar is opened again.
        let store = makeStore([app]) { XCTAssertEqual(app.now.captures, 0) }
        await store.capture()
        XCTAssertEqual(store.state(of: .claudeApp)?.problem, "Quit Claude first.")
        XCTAssertEqual(app.now.captures, 0, "a sign-in in doubt is not saved")

        app.set { $0.doubt = nil }
        let migrated = TestSwitch(0)
        let next = makeStore([app]) { migrated.value += 1 }
        await next.capture()
        XCTAssertEqual(migrated.value, 1)
        XCTAssertNil(next.state(of: .claudeApp)?.problem)
        XCTAssertEqual(app.now.captures, 1)
    }

    func testQuittingWaitsForTheChangeAndStartsNoOther() async throws {
        let gate = HeldResponse()
        let app = FakeSeat(.claudeApp, current: a, saved: [a, b], gate: gate)
        let code = FakeSeat(.claudeCode, current: a, saved: [a, b])
        let store = makeStore([app, code])
        var quits = 0
        XCTAssertEqual(AppDelegate.terminateReply(for: store, saving: { _ in nil }) { quits += 1 }, .terminateNow, "nothing is under way")

        let change = Task { await store.change(.claudeApp, to: b, ending: .upTo(0)) }
        await gate.waitUntilHeld()
        XCTAssertEqual(AppDelegate.terminateReply(for: store, saving: { _ in nil }) { quits += 1 }, .terminateLater)
        XCTAssertEqual(AppDelegate.terminateReply(for: store, saving: { _ in nil }) { quits += 1 }, .terminateLater, "asked twice")
        XCTAssertEqual(quits, 0)
        XCTAssertEqual(app.now.changes, [])

        await gate.release()
        _ = await change.value
        XCTAssertEqual(quits, 1, "one answer, once the change has ended")
        XCTAssertEqual(app.now.changes, [b])
        let refused = await store.change(.claudeCode, to: b, ending: .none)
        XCTAssertNotNil(refused)
        XCTAssertEqual(code.now.changes, [])
    }

    // MARK: Reading

    func testTheMigrationRunsOnceAndBeforeTheFirstLook() async {
        let code = FakeSeat(.claudeCode, current: a)
        let runs = TestSwitch(0)
        let store = makeStore([code]) {
            try? await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(code.now.inspections, 0)
            XCTAssertEqual(code.now.captures, 0)
            runs.value += 1
        }
        let account = a
        async let first: Void = store.refresh()
        async let second: Void = store.capture()
        async let third = store.plan(.claudeCode, to: account)
        _ = await (first, second, third)
        XCTAssertEqual(runs.value, 1)
        XCTAssertEqual(store.state(of: .claudeCode)?.current, [a])
    }

    func testSignInsAreCapturedRegularlyWithoutThePanel() async throws {
        let code = FakeSeat(.claudeCode, current: a)
        code.set { $0.captureFailure = "locked" }
        let store = makeStore([code], captureInterval: .milliseconds(20))
        store.start()
        try await waitUntil { code.now.captures >= 3 }
        store.stop()
        XCTAssertEqual(store.failures, [:], "a copy that wasn't saved is not a failed change")
    }

    func testAppsAreMarkedByTheirSignIn() async {
        defaults.set(["claude@aaaa1111": a.rawValue, "claude@bbbb2222": b.rawValue], forKey: AccountKeyStore.storageKey)
        let app = FakeSeat(.claudeApp, current: a), code = FakeSeat(.claudeCode, current: b)
        let store = makeStore([app, code])
        await store.refresh()
        XCTAssertEqual(store.apps(using: "claude@aaaa1111"), [.app(.claudeApp)])
        XCTAssertEqual(store.apps(using: "claude@bbbb2222"), [.app(.claudeCode)])
        XCTAssertEqual(store.apps(using: "claude@cccc3333"), [])

        code.set { $0.presence = .unused }
        await store.refresh()
        XCTAssertEqual(store.apps(using: "claude@bbbb2222"), [.app(.claudeCode)], "it is still signed in")

        code.set { $0.current = [] }
        await store.refresh()
        XCTAssertEqual(store.apps(using: "claude@aaaa1111"), [.mac([.claudeApp])], "the other app is signed out")
        XCTAssertEqual(store.apps(using: "claude@bbbb2222"), [])

        code.set { [a] in $0.current = [a] }
        await store.refresh()
        XCTAssertEqual(store.apps(using: "claude@aaaa1111"), [.mac([.claudeApp, .claudeCode])])
        XCTAssertEqual(store.apps(using: "claude@aaaa1111").map(\.tooltip), ["Claude Desktop and Claude CLI use this account"])
    }

    func testTheLastStateIsPublishedWithoutAddresses() async throws {
        let codex = FakeSeat(.codex, current: c)
        codex.set { $0.problem = "Codex refused <me@example.com>." }
        let store = makeStore([codex])
        await store.refresh()

        let data = try XCTUnwrap(defaults.data(forKey: SeatsReport.storageKey))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("@"))
        let report = try XCTUnwrap(SeatsReport.published(in: defaults))
        XCTAssertEqual(report.states.map(\.current), [[c]])
        XCTAssertEqual(report.states.first?.problem, "Codex refused <an account>.")
    }

    // MARK: Signing in with the browser

    /// Claude Code is on `a` and somebody signs in to `b` in the browser.
    private func waiting(
        _ seats: [FakeSeat], _ browser: FakeBrowser, for account: AccountKey? = nil, mayQuit: Bool = false
    ) async throws -> SeatStore {
        let store = makeStore(seats, browser: browser)
        await store.refresh()
        try await store.beginSignIn(seats[0].app, account ?? b, email: "b@example.com", ending: mayQuit ? .upTo(0) : .none)
        try await waitUntil { browser.now.open == seats[0].app }
        return store
    }

    func testTheBrowserIsWaitedForWhileEverythingElseGoesOn() async throws {
        let code = FakeSeat(.claudeCode, current: a), app = FakeSeat(.claudeApp, current: a, saved: [a, b])
        let browser = FakeBrowser()
        let store = try await waiting([code, app], browser)

        XCTAssertFalse(store.isBusy)
        XCTAssertEqual(store.pendingSignIns[.claudeCode]?.account, b)
        XCTAssertEqual(store.state(of: .claudeCode)?.current, [a], "it keeps its account until there is a new sign-in")
        XCTAssertEqual(browser.now.emails, ["b@example.com"])
        let failure = await store.change(.claudeApp, to: b, ending: .upTo(0))
        XCTAssertNil(failure)
        await store.capture()
        XCTAssertEqual(code.now.captures, 1)
        XCTAssertEqual(browser.now.open, .claudeCode)
        XCTAssertNotNil(store.pendingSignIns[.claudeCode])

        browser.signIn(.claudeCode, "acct-b/org-b")
        try await waitUntil { store.state(of: .claudeCode)?.current == [b] }
        XCTAssertNil(store.pendingSignIns[.claudeCode])
        XCTAssertEqual(store.failures, [:])
        XCTAssertEqual(code.now.adopted.map(\.mayQuit), [false])
    }

    func testANewSignInShowsAsAChangeAndWaitsForAnotherOne() async throws {
        let gates = (HeldResponse(), HeldResponse())
        let code = FakeSeat(.claudeCode, current: a, gate: gates.0), app = FakeSeat(.claudeApp, current: a, saved: [a, b], gate: gates.1)
        let browser = FakeBrowser()
        let store = try await waiting([code, app], browser, mayQuit: true)
        let change = Task { await store.change(.claudeApp, to: b, ending: .upTo(0)) }
        await gates.1.waitUntilHeld()
        browser.signIn(.claudeCode, "acct-b/org-b")
        try await waitUntil { browser.now.open == nil }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(store.busy?.app, .claudeApp)
        XCTAssertNotNil(store.pendingSignIns[.claudeCode])

        await gates.1.release()
        _ = await change.value
        await gates.0.waitUntilHeld()
        XCTAssertEqual(store.busy?.app, .claudeCode)
        XCTAssertEqual(store.busy?.account, b)
        XCTAssertNil(store.pendingSignIns[.claudeCode])
        // Too late to give up.
        await store.cancelSignIn(to: .claudeCode)
        await gates.0.release()
        try await waitUntil { !store.isBusy }
        XCTAssertEqual(store.state(of: .claudeCode)?.current, [b])
        XCTAssertEqual(code.now.adopted.map(\.mayQuit), [true])
    }

    func testCancellingLeavesEverythingAsItWas() async throws {
        let code = FakeSeat(.claudeCode, current: a), browser = FakeBrowser()
        let store = try await waiting([code], browser)
        await store.cancelSignIn(to: .claudeCode)
        XCTAssertNil(browser.now.open, "it has ended by then")
        XCTAssertEqual(store.pendingSignIns, [:])
        XCTAssertEqual(store.failures, [:])
        XCTAssertEqual(code.now.adopted.count, 0)
        XCTAssertEqual(code.now.current, [a])
        // Nothing is left that would stop the next one.
        try await store.beginSignIn(.claudeCode, b, ending: .none)
        try await waitUntil { browser.now.open == .claudeCode }
        await store.cancelSignIn(to: .claudeCode)
    }

    func testCancellingDoesNotReachTheSignInStartedRightAfter() async throws {
        let code = FakeSeat(.claudeCode, current: a), browser = FakeBrowser()
        for _ in 0..<20 {
            let store = try await waiting([code], browser)
            let cancel = Task { await store.cancelSignIn(to: .claudeCode) }
            await Task.yield()
            try await store.beginSignIn(.claudeCode, b, ending: .none)
            await cancel.value
            try await Task.sleep(for: .milliseconds(20))
            XCTAssertNotNil(store.pendingSignIns[.claudeCode])
            XCTAssertEqual(browser.now.open, .claudeCode)
            await store.cancelSignIn(to: .claudeCode)
        }
    }

    func testChoosingAnotherAccountOrSignInEndsTheOneInTheBrowser() async throws {
        let d = AccountKey(provider: "codex", identity: "id/d@example.com")
        let code = FakeSeat(.claudeCode, current: a, saved: [a, b])
        let codex = FakeSeat(.codex, current: c), app = FakeSeat(.claudeApp, current: a)
        let browser = FakeBrowser()
        let store = try await waiting([code, codex, app], browser)

        try await store.beginSignIn(.codex, d, ending: .none)
        XCTAssertNil(store.pendingSignIns[.claudeCode])
        XCTAssertEqual(browser.now.closed, 1, "the first has ended before the second begins")
        try await waitUntil { browser.now.open == .codex }

        try await store.beginSignIn(.claudeCode, b, ending: .none)
        try await waitUntil { browser.now.open == .claudeCode }
        await store.change(.claudeCode, to: b, ending: .none)
        XCTAssertNil(browser.now.open)
        XCTAssertEqual(code.now.changes, [b])
        XCTAssertEqual(store.failures, [:])

        try await store.beginSignIn(.codex, d, ending: .none)
        try await waitUntil { browser.now.open == .codex }
        try await store.beginSignIn(.claudeApp, b, ending: .upTo(0))
        XCTAssertNil(browser.now.open)
        XCTAssertEqual(Set(store.pendingSignIns.keys), [.claudeApp])
        XCTAssertEqual(codex.now.adopted.count, 0)
    }

    func testARefusalAndAFailureAreLeftUnderTheApp() async throws {
        let code = FakeSeat(.claudeCode, current: a), browser = FakeBrowser()
        code.set { $0.refusal = "Close the session first." }
        let store = makeStore([code], browser: browser)
        try await store.beginSignIn(.claudeCode, b, ending: .none)
        try await waitUntil { store.failures == [.claudeCode: "Close the session first."] }
        XCTAssertEqual(browser.now.emails.count, 0, "the browser never opened")
        XCTAssertEqual(store.pendingSignIns, [:])

        code.set { $0.refusal = nil; $0.failure = "A session has started." }
        try await store.beginSignIn(.claudeCode, b, ending: .none)
        XCTAssertEqual(store.failures, [:])
        try await waitUntil { browser.now.open != nil }
        browser.signIn(.claudeCode, "acct-b/org-b")
        try await waitUntil { store.failures == [.claudeCode: "A session has started."] }
        XCTAssertFalse(store.isBusy)
    }

    func testAnotherAccountsSignInChangesNothing() async throws {
        let code = FakeSeat(.claudeCode, current: a), browser = FakeBrowser()
        let store = try await waiting([code], browser)
        browser.signIn(.claudeCode, "acct-x/org-x", email: "x@example.com")
        try await waitUntil { store.failures == [.claudeCode: "You signed in with a different account. Try again."] }
        XCTAssertEqual(code.now.adopted.count, 0)
        XCTAssertEqual(store.pendingSignIns, [:])
    }

    func testQuittingEndsTheSignInAndWaitsUntilNothingIsLeft() async throws {
        let code = FakeSeat(.claudeCode, current: a), browser = FakeBrowser()
        let store = try await waiting([code], browser)
        var quits = 0
        XCTAssertEqual(AppDelegate.terminateReply(for: store, saving: { _ in nil }) { quits += 1; XCTAssertNil(browser.now.open) }, .terminateLater)
        XCTAssertEqual(AppDelegate.terminateReply(for: store, saving: { _ in nil }) { quits += 1 }, .terminateLater, "asked twice")
        XCTAssertEqual(quits, 0)
        try await waitUntil { quits == 1 }
        XCTAssertEqual(browser.now.closed, 1)
        do {
            try await store.beginSignIn(.claudeCode, b, ending: .none)
            XCTFail("CrossBar is quitting")
        } catch {}
        XCTAssertNil(browser.now.open)
    }

    func testLeftoversAreClearedOnceAtLaunch() async {
        let browser = FakeBrowser()
        let store = makeStore([FakeSeat(.claudeCode, current: a)], browser: browser)
        await store.refresh()
        await store.capture()
        XCTAssertEqual(browser.now.clearings, 1)
    }

    // MARK: Signing in in the app

    func testCancellingPutsThePreviousAccountBack() async throws {
        let app = FakeSeat(.claudeApp, current: a)
        let store = makeStore([app])
        await store.refresh()
        try await store.beginSignIn(.claudeApp, b, ending: .upTo(0))
        XCTAssertEqual(store.state(of: .claudeApp)?.current, [])
        XCTAssertNotNil(store.pendingSignIns[.claudeApp])
        await store.cancelSignIn(to: .claudeApp)
        XCTAssertEqual(app.now.changes, [a])
        XCTAssertEqual(app.now.limits, [.upTo(0)])
        XCTAssertEqual(store.state(of: .claudeApp)?.current, [a])
        XCTAssertEqual(store.pendingSignIns, [:])

        // Somebody signs in right before Cancel is pressed.
        try await store.beginSignIn(.claudeApp, b, ending: .upTo(0))
        app.set { [b] in $0.current = [b] }
        await store.cancelSignIn(to: .claudeApp)
        XCTAssertEqual(app.now.current, [b])
        XCTAssertEqual(store.pendingSignIns, [:])
        XCTAssertEqual(app.now.changes, [a])

        // There was no account to go back to.
        app.set { $0.current = [] }
        try await store.beginSignIn(.claudeApp, a, ending: .upTo(0))
        await store.cancelSignIn(to: .claudeApp)
        XCTAssertEqual(app.now.changes, [a])
        XCTAssertEqual(store.pendingSignIns, [:])
    }

    func testASecondSignInStillKnowsWhoWasSignedInBeforeTheFirst() async throws {
        let app = FakeSeat(.claudeApp, current: a), d = AccountKey(provider: "claude", identity: "acct-d/org-d")
        let store = makeStore([app])
        await store.refresh()
        try await store.beginSignIn(.claudeApp, b, ending: .upTo(0))
        try await store.beginSignIn(.claudeApp, d, ending: .upTo(0))
        await store.cancelSignIn(to: .claudeApp)
        XCTAssertEqual(app.now.changes, [a])

        // The second one doesn't start, so the first goes on.
        try await store.beginSignIn(.claudeApp, b, ending: .upTo(0))
        app.set { $0.failure = "It did not open." }
        try? await store.beginSignIn(.claudeApp, d, ending: .upTo(0))
        XCTAssertEqual(store.pendingSignIns[.claudeApp]?.account, b)
        app.set { $0.failure = nil }
        await store.cancelSignIn(to: .claudeApp)
        XCTAssertEqual(app.now.changes, [a, a])

        // Cancelling fails, so it can be tried again.
        try await store.beginSignIn(.claudeApp, b, ending: .upTo(0))
        app.set { $0.failure = "Claude stayed open." }
        await store.cancelSignIn(to: .claudeApp)
        XCTAssertEqual(store.failures, [.claudeApp: "Claude stayed open."])
        XCTAssertNotNil(store.pendingSignIns[.claudeApp])
        app.set { $0.failure = nil }
        await store.cancelSignIn(to: .claudeApp)
        XCTAssertEqual(app.now.changes, [a, a, a])

        // Somebody has signed in since the last look, so there is no first one any more.
        try await store.beginSignIn(.claudeApp, b, ending: .upTo(0))
        app.set { [b] in $0.current = [b]; $0.failure = "It did not open." }
        try? await store.beginSignIn(.claudeApp, d, ending: .upTo(0))
        XCTAssertEqual(store.pendingSignIns, [:])
    }

    // MARK: Addresses

    func testAnUnknownAccountsAddressStaysInMemory() async throws {
        defaults.set(["claude@aaaa1111": a.rawValue], forKey: AccountKeyStore.storageKey)
        let code = FakeSeat(.claudeCode, current: a, saved: [a, b]), codex = FakeSeat(.codex, current: c)
        code.set { [a, b] in $0.addresses = [a: "a@example.com", b: "b@example.com"] }
        codex.set { [c] in $0.addresses = [c: "c@example.com"] }
        let store = makeStore([code, codex])
        await store.refresh()
        try await waitUntil { store.addresses.count == 2 }
        XCTAssertEqual(store.addresses, [b: "b@example.com", c: "c@example.com"], "CrossBar has a name for the other one")

        await store.refresh()
        let reply = await store.answer(.state)
        XCTAssertFalse("\(SeatsSignal.userInfo(.finished(reply)))".contains("@"))
        XCTAssertFalse("\(defaults.dictionaryRepresentation())".contains("example.com"))
        let data = try XCTUnwrap(defaults.data(forKey: SeatsReport.storageKey))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("@"))
    }

    func testAReportOfAnEarlierVersionCanStillBeRead() throws {
        let old = #"{"app":"codex","presence":"inUse","current":[],"ready":[],"effect":"immediate"}"#
        let state = try JSONDecoder().decode(SeatState.self, from: Data(old.utf8))
        XCTAssertNil(state.ended)
    }

    // MARK: Adding an account

    func testTheClaudeAppNeedsASignInOnlyForAnAccountItNeverHad() async throws {
        let app = FakeSeat(.claudeApp, current: a)
        let store = makeStore([app])
        var needed = await store.claudeAppNeedsSignIn(to: "acct-a/org-a")
        XCTAssertNil(needed)
        needed = await store.claudeAppNeedsSignIn(to: "acct-b/org-b")
        XCTAssertEqual(needed, .upTo(0))
        app.set { $0.effect = .immediate }
        needed = await store.claudeAppNeedsSignIn(to: "acct-b/org-b")
        XCTAssertEqual(needed, SessionLimit.none)
        app.set { $0.effect = .restartsApp }
        app.set { $0.saved = [AccountKey(provider: "claude", identity: "acct-b/org-b")] }
        needed = await store.claudeAppNeedsSignIn(to: "acct-b/org-b")
        XCTAssertNil(needed)
        app.set { $0.saved = []; $0.presence = .notInstalled }
        needed = await store.claudeAppNeedsSignIn(to: "acct-b/org-b")
        XCTAssertNil(needed)

        try await store.openClaudeAppSignIn(for: "acct-b/org-b", ending: .upTo(0))
        XCTAssertEqual(app.now.signIns, [b])
        XCTAssertNil(store.busy)
        app.set { $0.failure = "It did not open." }
        do {
            try await store.openClaudeAppSignIn(for: "acct-b/org-b", ending: .upTo(0))
            XCTFail("the failure must reach the sheet")
        } catch {
            XCTAssertEqual(error.localizedDescription, "It did not open.")
        }
    }

    // MARK: Command line

    func testUseChangesOneAppAndAnswersWithTheState() async {
        let app = FakeSeat(.claudeApp, current: a, saved: [a, b]), code = FakeSeat(.claudeCode, current: a, saved: [a, b])
        let store = makeStore([app, code])

        var reply = await store.answer(.use(.claudeCode, b, endsSessions: false))
        XCTAssertEqual(reply.outcome, .changed)
        XCTAssertNil(reply.error)
        XCTAssertEqual(reply.report.states.map(\.current), [[a], [b]])

        reply = await store.answer(.use(.claudeCode, b, endsSessions: false))
        XCTAssertEqual(reply.outcome, .alreadyActive)
        XCTAssertEqual(code.now.changes, [b])

        code.set { $0.refusal = "Close it first." }
        reply = await store.answer(.use(.claudeCode, a, endsSessions: true))
        XCTAssertNil(reply.outcome)
        XCTAssertEqual(reply.error, "Close it first.")
        XCTAssertEqual(app.now.changes, [])
    }

    /// Its sign-in has ended, so being on it already is no success.
    func testUseSaysThatTheCurrentSignInHasEnded() async {
        let codex = FakeSeat(.codex, current: c)
        codex.set { $0.refusal = "The sign-in has ended." }
        let reply = await makeStore([codex]).answer(.use(.codex, c, endsSessions: false))
        XCTAssertNil(reply.outcome)
        XCTAssertEqual(reply.error, "The sign-in has ended.")
    }

    func testEndingSessionsHasToBeAskedFor() async {
        let app = FakeSeat(.claudeApp, current: a, saved: [a, b])
        app.set { $0.runningSessions = 2 }
        let store = makeStore([app])

        var reply = await store.answer(.use(.claudeApp, b, endsSessions: false))
        XCTAssertEqual(reply.error?.contains("2 Code sessions"), true)
        XCTAssertEqual(app.now.changes, [])

        reply = await store.answer(.use(.claudeApp, b, endsSessions: true))
        XCTAssertEqual(reply.outcome, .changed)
    }

    func testUseEverywhereCountsBeforeChangingTheFirstApp() async {
        let gate = HeldResponse()
        let code = FakeSeat(.claudeCode, current: a, saved: [a, b], gate: gate)
        let app = FakeSeat(.claudeApp, current: a, saved: [a, b])
        app.set { $0.runningSessions = 1 }
        let store = makeStore([code, app])
        let request = Task { await store.answer(.useEverywhere(.claude, b)) }
        await gate.waitUntilHeld()
        app.set { $0.runningSessions = 2 }
        await gate.release()
        let reply = await request.value
        XCTAssertEqual(code.now.changes, [b])
        XCTAssertEqual(app.now.changes, [])
        XCTAssertTrue(reply.error?.contains("Try again") == true)
    }

    func testUseEverywhereSkipsAppsWithNoCopyAndGoesOnAfterARefusal() async {
        let app = FakeSeat(.claudeApp, current: a), code = FakeSeat(.claudeCode, current: a, saved: [a, b])
        let store = makeStore([app, code])

        // The Claude app never had B, so it keeps its sign-in.
        var reply = await store.answer(.useEverywhere(.claude, b))
        XCTAssertEqual(reply.outcome, .changed)
        XCTAssertEqual(app.now.changes, [])
        XCTAssertEqual(code.now.changes, [b])

        reply = await store.answer(.useEverywhere(.claude, b))
        XCTAssertEqual(reply.outcome, .alreadyActive)

        // Claude Code goes first and refuses; the Claude app is changed all the same.
        app.set { [a, b] in $0.saved = [a, b]; $0.current = [b] }
        code.set { $0.refusal = "Close the Claude Code session first." }
        reply = await store.answer(.useEverywhere(.claude, a))
        XCTAssertNil(reply.outcome)
        XCTAssertEqual(
            reply.error, "Claude Desktop changed to this account, but Claude CLI did not. Close the Claude Code session first.")
        XCTAssertEqual(reply.report.states.map(\.current), [[a], [b]])
    }

    func testUseEverywhereWithNoCopyAnywhereIsRefused() async {
        let store = makeStore([FakeSeat(.claudeApp, current: a), FakeSeat(.claudeCode)])
        let reply = await store.answer(.useEverywhere(.claude, b))
        XCTAssertEqual(
            reply.error,
            "You haven't signed in to this account on this Mac. Sign in to it in Claude CLI or Claude Desktop.")
    }
}

@MainActor
final class SeatsSignalTests: XCTestCase {
    private let account = AccountKey(provider: "claude", identity: "a/o")
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testRequestsRoundTrip() {
        for request: SeatsRequest in [
            .state, .use(.claudeApp, account, endsSessions: true), .use(.claudeCode, account, endsSessions: false),
            .useEverywhere(.claude, account)
        ] {
            XCTAssertEqual(SeatsSignal.request(in: SeatsSignal.userInfo(request, sentAt: now), now: now), request)
        }
    }

    func testMalformedAndLateRequestsAreIgnored() {
        let good = SeatsSignal.userInfo(.use(.claudeApp, account, endsSessions: false), sentAt: now)
        XCTAssertNil(SeatsSignal.request(in: nil, now: now))
        XCTAssertNil(SeatsSignal.request(in: good, now: now.addingTimeInterval(SeatsSignal.answerTimeout)))
        for (key, value): (String, Any?) in [
            ("sentAt", nil), ("request", "erase"), ("app", "finder"), ("app", "codex"), ("account", nil), ("account", 5)
        ] {
            var info = good
            info[key] = value
            XCTAssertNil(SeatsSignal.request(in: info, now: now), "\(key)")
        }
    }

    func testAnswersRoundTripWithoutAddresses() {
        let reply = SeatsReply(
            report: SeatsReport(savedAt: now, states: [
                SeatState(app: .codex, presence: .inUse, current: [account], effect: .restartsApp, problem: "for me@example.com")
            ]), error: "me@example.com is gone")
        let info = SeatsSignal.userInfo(.finished(reply))
        XCTAssertFalse("\(info)".contains("@"))
        XCTAssertEqual(SeatsSignal.answer(in: info), .finished(reply))
        XCTAssertEqual(SeatsSignal.answer(in: SeatsSignal.userInfo(.accepted)), .accepted)
        XCTAssertNil(SeatsSignal.answer(in: ["state": "finished", "reply": "{"]))
    }

    func testTheListenerAnswersThroughTheDistributedCenter() async throws {
        let bundleID = "io.github.leesj-dev.crossbar.tests.\(UUID().uuidString)"
        let reply = SeatsReply(report: SeatsReport(savedAt: now, states: []), outcome: .changed)
        var requests: [SeatsRequest] = []
        let listener = SeatsListener(bundleIdentifier: bundleID) { request in
            requests.append(request)
            return reply
        }
        defer { listener.stop() }
        let center = DistributedNotificationCenter.default()
        let requestID = UUID().uuidString
        var answers: [SeatsSignal.Answer?] = []
        let observer = center.addObserver(
            forName: SeatsSignal.replyName(bundleIdentifier: bundleID), object: requestID, queue: .main
        ) { notification in
            let answer = SeatsSignal.answer(in: notification.userInfo)
            MainActor.assumeIsolated { answers.append(answer) }
        }
        defer { center.removeObserver(observer) }

        let request = SeatsRequest.use(.claudeCode, account, endsSessions: false)
        center.postNotificationName(
            SeatsSignal.requestName(bundleIdentifier: bundleID), object: requestID,
            userInfo: SeatsSignal.userInfo(request, sentAt: Date()), deliverImmediately: true)
        for _ in 0..<200 where answers.count < 2 { try await Task.sleep(for: .milliseconds(25)) }

        XCTAssertEqual(requests, [request])
        XCTAssertEqual(answers, [.accepted, .finished(reply)])
    }
}

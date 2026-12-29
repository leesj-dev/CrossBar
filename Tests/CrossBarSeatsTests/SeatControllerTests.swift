import Foundation
import os
import XCTest
@testable import CrossBarSeats

/// An app whose account changes in memory.
private final class FakeSeat: SeatAdapter {
    struct State {
        var current: AccountKey?
        var changes = 0
        var captures = 0
        var refusal: String?
        var failure: SeatError?
        var signIns: [AccountKey] = []
        var address: String?
        var recoveries: [UnfinishedChange] = []
        /// Why a change that was cut short can't be settled.
        var doubt: SeatError?
        /// Whether a change waits, once it has begun, until this is false again.
        var isHeld = false
        var hasBegun = false
    }

    let app: SeatApp
    let state = OSAllocatedUnfairLock(initialState: State())
    let delay: Duration

    init(_ app: SeatApp, delay: Duration = .zero) {
        self.app = app
        self.delay = delay
    }

    func inspect() async -> SeatState {
        SeatState(app: app, presence: .inUse, current: Set([state.withLock { $0.current }].compactMap { $0 }), effect: .immediate)
    }
    func capture() async throws { state.withLock { $0.captures += 1 } }
    func plan(_ account: AccountKey) async -> ChangePlan {
        ChangePlan(app: app, account: account, effect: .immediate, refusal: state.withLock { $0.refusal })
    }
    func change(to account: AccountKey, ending limit: SessionLimit) async throws -> SeatState {
        state.withLock { $0.hasBegun = true }
        let deadline = ContinuousClock.now + .seconds(10)
        while state.withLock({ $0.isHeld }), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        try? await Task.sleep(for: delay)
        try state.withLock {
            if let failure = $0.failure { throw failure }
            $0.current = account
            $0.changes += 1
        }
        return await inspect()
    }
    func beginSignIn(_ account: AccountKey, ending limit: SessionLimit) async throws { state.withLock { $0.signIns.append(account) } }
    func prepareSignIn(_ account: AccountKey) async throws {
        try state.withLock { if let refusal = $0.refusal { throw SeatError(refusal) } }
    }
    func adopt(_ signIn: NewSignIn, mayQuit: Bool) async throws -> SeatState { try await change(to: signIn.account, ending: .none) }
    func address(of account: AccountKey) async -> String? { state.withLock { $0.address } }
    func recover(_ change: UnfinishedChange) async throws {
        try state.withLock {
            $0.recoveries.append(change)
            if let doubt = $0.doubt { throw doubt }
        }
    }
}

/// A browser that answers at once, or when the test says so.
private final class FakeBrowser: BrowserSignIn {
    let answer: NewSignIn
    let state = OSAllocatedUnfairLock<(emails: [String?], isOpen: Bool)>(initialState: ([], false))
    let waits: Bool

    init(_ answer: NewSignIn, waits: Bool = false) {
        self.answer = answer
        self.waits = waits
    }

    func signIn(to app: SeatApp, email: String?) async throws -> NewSignIn {
        state.withLock { $0 = ($0.emails + [email], true) }
        defer { state.withLock { $0.isOpen = false } }
        if waits { try await Task.sleep(for: .seconds(30)) }
        return answer
    }
    func clearLeftovers() async {}
}

final class SeatControllerTests: XCTestCase {
    private var home: TestHome!
    private let account = AccountKey(provider: "claude", identity: "a/o")
    private var lockFile: URL { home.url.appendingPathComponent("SignIns/.lock") }

    override func setUp() { home = TestHome() }
    override func tearDown() { home.tearDown() }

    private func controller(_ seats: [FakeSeat]) -> SeatController {
        SeatController(adapters: seats, lockFile: lockFile, lockWait: .milliseconds(50))
    }

    func test_aChangeTouchesExactlyOneApp() async throws {
        let seats = SeatApp.allCases.map { FakeSeat($0) }
        let controller = controller(seats)

        try await controller.change(.claudeCode, to: account, ending: .none)

        for seat in seats {
            XCTAssertEqual(seat.state.withLock { $0.changes }, seat.app == .claudeCode ? 1 : 0, seat.app.rawValue)
        }
        let states = await controller.states()
        XCTAssertEqual(states.filter { !$0.current.isEmpty }.map(\.app), [.claudeCode])
    }

    func test_oneChangeAtATime() async throws {
        let held = try XCTUnwrap(ChangeLock.acquire(lockFile))
        let seat = FakeSeat(.claudeCode)
        let controller = controller([seat])
        await assertRefused(try await controller.change(.claudeCode, to: account, ending: .none), "Another account is being changed")
        await assertRefused(try await controller.beginSignIn(.claudeCode, account, ending: .none), "Another account is being changed")
        await assertRefused(try await controller.signInWithBrowser(.claudeCode, to: account), "Another account is being changed")
        await controller.capture()
        XCTAssertEqual(seat.state.withLock { $0.captures }, 0)
        withExtendedLifetime(held) {}
    }

    func test_twoChangesInOneProcessExcludeEachOther() async throws {
        let slow = FakeSeat(.claudeCode)
        slow.state.withLock { $0.isHeld = true }
        let controller = controller([slow, FakeSeat(.codex)])
        let account = account
        async let first = controller.change(.claudeCode, to: account, ending: .none)
        let deadline = ContinuousClock.now + .seconds(10)
        while !slow.state.withLock({ $0.hasBegun }), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        await assertRefused(try await controller.change(.codex, to: account, ending: .none), "Another account is being changed")
        slow.state.withLock { $0.isHeld = false }
        _ = try await first
    }

    /// Earlier versions lock this file with `flock`, so holding it the same way stands in for one.
    func test_theLockIsTheOneEarlierVersionsUse() throws {
        let home = URL(fileURLWithPath: "/Users/example")
        XCTAssertEqual(
            SeatController.lockFile(home).path, "/Users/example/Library/Application Support/CrossBar/SignIns/.lock")

        try FileManager.default.createDirectory(at: lockFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let descriptor = open(lockFile.path, O_CREAT | O_RDWR, 0o600)
        defer { close(descriptor) }
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        XCTAssertNil(try ChangeLock.acquire(lockFile))
        flock(descriptor, LOCK_UN)
        XCTAssertNotNil(try ChangeLock.acquire(lockFile))
    }

    func test_aRefusedPlanChangesNothing() async throws {
        let seat = FakeSeat(.codex)
        seat.state.withLock { $0.refusal = "Close Codex first." }
        await assertRefused(try await controller([seat]).change(.codex, to: account, ending: .none), "Close Codex first.")
        XCTAssertEqual(seat.state.withLock { $0.changes }, 0)
    }

    func test_aFailedRestoreStaysAProblemUntilSomeoneSignsIn() async throws {
        let seat = FakeSeat(.codex)
        let controller = controller([seat])
        seat.state.withLock { $0.failure = SeatError("It failed.") }
        await assertRefused(try await controller.change(.codex, to: account, ending: .none))
        var state = await controller.state(of: .codex)
        XCTAssertNil(state?.problem, "the previous sign-in was put back")

        seat.state.withLock { $0.failure = SeatError("It could not be put back.", leftChanged: true) }
        await assertRefused(try await controller.change(.codex, to: account, ending: .none))
        state = await controller.state(of: .codex)
        XCTAssertEqual(state?.problem, "It could not be put back.")

        seat.state.withLock { $0.current = AccountKey(provider: "codex", identity: "someone") }
        state = await controller.state(of: .codex)
        XCTAssertNil(state?.problem)
    }

    func test_aProblemThatStaysOutlivesTheAppAndStopsEverySave() async throws {
        let (seat, other) = (FakeSeat(.codex), FakeSeat(.claudeCode))
        seat.state.withLock { $0.failure = SeatError("It could not be put back.", leftChanged: true) }
        await assertRefused(try await home.controller(seat, other).change(.codex, to: account, ending: .none))
        seat.state.withLock { $0.failure = nil; $0.doubt = SeatError("Quit it first.") }

        // CrossBar is opened again.
        let controller = home.controller(seat, other)
        var problems = await controller.recover()
        XCTAssertEqual(problems, [.codex: "Quit it first."])
        XCTAssertEqual(seat.state.withLock { $0.recoveries.last?.phase }, .notPutBack)
        XCTAssertEqual(seat.state.withLock { $0.recoveries.last?.target }, account)
        var state = await controller.state(of: .codex)
        XCTAssertEqual(state?.problem, "Quit it first.")
        let plan = await controller.plan(.codex, to: account)
        XCTAssertEqual(plan.refusal, "Quit it first.")
        problems = await controller.capture()
        XCTAssertEqual(problems, [.codex: "Quit it first."])
        XCTAssertEqual(seat.state.withLock { $0.captures }, 0)
        XCTAssertEqual(other.state.withLock { $0.captures }, 1, "the other apps are saved")
        await assertRefused(try await controller.change(.codex, to: account, ending: .none), "Quit it first.")
        await assertRefused(try await controller.beginSignIn(.codex, account, ending: .none), "Quit it first.")
        await assertRefused(try await controller.signInWithBrowser(.codex, to: account), "Quit it first.")
        XCTAssertEqual(seat.state.withLock { $0.changes }, 0)

        seat.state.withLock { $0.doubt = nil }
        problems = await controller.capture()
        XCTAssertTrue(problems.isEmpty)
        XCTAssertEqual(seat.state.withLock { $0.captures }, 1)
        state = await controller.state(of: .codex)
        XCTAssertNil(state?.problem)
        XCTAssertNil(try home.journal.entry(.codex))
    }

    func test_aChangeThatEndedLeavesNoRecord() async throws {
        let seat = FakeSeat(.codex)
        for failure in [nil, SeatError("It failed and was put back.")] {
            // What the adapter notes right before it writes.
            try home.journal.begin(.claudeApp, from: nil, to: account, now: Date())
            try home.journal.begin(.codex, from: nil, to: account, now: Date())
            seat.state.withLock { $0.failure = failure }
            _ = try? await home.controller(seat).change(.codex, to: account, ending: .none)
            XCTAssertNil(try home.journal.entry(.codex))
            XCTAssertNotNil(try home.journal.entry(.claudeApp), "another app's stays")
        }
    }

    func test_aRecordThatCannotBeReadStopsEverySave() async throws {
        try write(Data("{".utf8), to: home.journal.url)
        let seat = FakeSeat(.codex)
        let controller = home.controller(seat)
        let problems = await controller.capture()
        XCTAssertTrue(problems[.codex]?.contains("can't read its record") == true)
        XCTAssertEqual(seat.state.withLock { $0.captures }, 0)
        await assertRefused(try await controller.change(.codex, to: account, ending: .none), "can't read its record")
        XCTAssertTrue(problems[.codex]?.contains("delete") == true, "it says what to do")

        // The user follows that while CrossBar is open.
        try FileManager.default.removeItem(at: home.journal.url)
        let later = await controller.capture()
        XCTAssertTrue(later.isEmpty, "\(later)")
        let state = await controller.state(of: .codex)
        XCTAssertNil(state?.problem)
        let plan = await controller.plan(.codex, to: account)
        XCTAssertNil(plan.refusal)
        try await controller.change(.codex, to: account, ending: .none)
    }

    /// A later version of CrossBar can know phases this one doesn't.
    func test_anEntryThatCannotBeReadHoldsUpOnlyItsOwnApp() async throws {
        let entry: [String: Any] = ["phase": "someday", "since": 1]
        try write(json(["codex": entry]), to: home.journal.url)
        let (codex, other) = (FakeSeat(.codex), FakeSeat(.claudeCode))
        let controller = home.controller(codex, other)

        let problems = await controller.capture()
        XCTAssertEqual(Set(problems.keys), [.codex])
        XCTAssertEqual(codex.state.withLock { $0.captures }, 0)
        XCTAssertEqual(other.state.withLock { $0.captures }, 1)
        await assertRefused(try await controller.change(.codex, to: account, ending: .none), "can't read its record")

        try home.journal.begin(.claudeCode, from: nil, to: account, now: Date())
        try await controller.change(.claudeCode, to: account, ending: .none)
        XCTAssertNil(try home.journal.entry(.claudeCode))
        let left = object(try Data(contentsOf: home.journal.url))
        XCTAssertEqual((left["codex"] as? [String: Any])?["phase"] as? String, "someday", "it is kept as it was")
    }

    func test_theRecordIsPrivateAndNamesAccountsByKeyOnly() throws {
        let (a, b) = (SeatApp.codex.key("id/one@example.com"), SeatApp.codex.key("id/two@example.com"))
        try home.journal.begin(.codex, from: a, to: b, now: Date(timeIntervalSince1970: 1_000))
        let mode = try FileManager.default.attributesOfItem(atPath: home.journal.url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertEqual(home.journal.url.deletingLastPathComponent(), lockFile.deletingLastPathComponent())
        let entry = try XCTUnwrap(object(Data(contentsOf: home.journal.url))["codex"] as? [String: Any])
        XCTAssertEqual(Set(entry.keys), ["previous", "target", "phase", "since"])
        XCTAssertEqual(entry["previous"] as? String, a.rawValue)
        try home.journal.clear(.codex)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.journal.url.path))
    }

    func test_aCallerThatGoesAwayDoesNotStopTheChange() async throws {
        let seat = FakeSeat(.codex, delay: .milliseconds(100))
        let controller = controller([seat])
        let account = account
        let caller = Task { try await controller.change(.codex, to: account, ending: .none) }
        try await Task.sleep(for: .milliseconds(30))
        caller.cancel()
        _ = try? await caller.value
        XCTAssertEqual(seat.state.withLock { $0.changes }, 1)
    }

    // MARK: The browser

    private func newSignIn(_ identity: String, email: String? = "a@example.com") -> NewSignIn {
        NewSignIn(app: .claudeCode, identity: identity, payload: Data("{}".utf8), email: email)
    }

    private func controller(_ seats: [FakeSeat], _ browser: FakeBrowser) -> SeatController {
        SeatController(adapters: seats, browser: browser, lockFile: lockFile, lockWait: .milliseconds(50))
    }

    func test_nothingIsLockedWhileTheBrowserIsOpen() async throws {
        let (seat, other) = (FakeSeat(.claudeCode), FakeSeat(.codex))
        let browser = FakeBrowser(newSignIn("a/o"), waits: true)
        let controller = controller([seat, other], browser)
        let account = account
        let task = Task { try await controller.signInWithBrowser(.claudeCode, to: account) }
        for _ in 0..<500 where !browser.state.withLock({ $0.isOpen }) { try await Task.sleep(for: .milliseconds(5)) }

        let failed = await controller.capture()
        XCTAssertTrue(failed.isEmpty)
        XCTAssertEqual(seat.state.withLock { $0.captures }, 1, "the app's own sign-in is still saved")
        try await controller.change(.codex, to: AccountKey(provider: "codex", identity: "x"), ending: .none)
        XCTAssertEqual(seat.state.withLock { $0.changes }, 0)

        task.cancel()
        do {
            _ = try await task.value
            XCTFail("it was cancelled")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(browser.state.withLock { $0.isOpen }, false)
    }

    func test_whatAdoptingWouldRefuseIsRefusedBeforeTheBrowserOpens() async throws {
        let seat = FakeSeat(.claudeCode)
        seat.state.withLock { $0.refusal = "Close it first." }
        let browser = FakeBrowser(newSignIn("a/o"))
        await assertRefused(try await controller([seat], browser).signInWithBrowser(.claudeCode, to: account), "Close it first.")
        XCTAssertEqual(browser.state.withLock { $0.emails.count }, 0)
    }

    func test_theAddressTheSignInNamesIsFilledInBeforeAGuess() async throws {
        let seat = FakeSeat(.claudeCode)
        let browser = FakeBrowser(newSignIn("a/o"))
        let controller = controller([seat], browser)
        _ = try await controller.signInWithBrowser(.claudeCode, to: account, email: "guess@example.com")
        seat.state.withLock { $0.address = "known@example.com" }
        _ = try await controller.signInWithBrowser(.claudeCode, to: account, email: "guess@example.com")
        XCTAssertEqual(browser.state.withLock { $0.emails }, ["guess@example.com", "known@example.com"])
    }

    func test_anotherAccountsSignInIsDropped() async throws {
        let seat = FakeSeat(.claudeCode)
        let messages = [
            "other@example.com": "You signed in with a different account. Try again.",
            "A@example.com": "You signed in to a different organization. Try again."
        ]
        for (email, message) in messages {
            let browser = FakeBrowser(newSignIn("b/o", email: email))
            let error = await assertRefused(
                try await controller([seat], browser).signInWithBrowser(.claudeCode, to: account, email: "a@example.com"), message)
            XCTAssertEqual(error?.message, message)
        }
        XCTAssertEqual(seat.state.withLock { $0.changes }, 0)
    }

    func test_captureSavesEveryAppWithoutAChange() async {
        let seats = SeatApp.allCases.map { FakeSeat($0) }
        let failed = await controller(seats).capture()
        XCTAssertTrue(failed.isEmpty)
        for seat in seats { XCTAssertEqual(seat.state.withLock { $0.captures }, 1) }
    }

    func test_anIsolatedControllerSeesNothingOfThisMac() async {
        let controller = SeatController.isolated(home: home.url)
        let states = await controller.states()
        XCTAssertEqual(states.map(\.app), SeatApp.allCases)
        XCTAssertTrue(states.allSatisfy { $0.presence == .notInstalled && $0.current.isEmpty && $0.ready.isEmpty && $0.problem == nil })
        await assertRefused(try await controller.change(.codex, to: account, ending: .none), "You haven't signed in to this account.")
        await assertRefused(try await controller.beginSignIn(.claudeApp, account, ending: .none))
        await assertRefused(try await controller.signInWithBrowser(.codex, to: account), "no browser")
    }

    func test_noTextUsesWordsTheScreensAvoid() {
        let texts = [SeatError.noCopy, .damagedCopy, .endedCopy, SeatApp.claudeApp.unsettled()].map(\.message)
        for word in ["Switch", "hub", "base Mac", "seat"] {
            XCTAssertFalse(texts.contains { $0.localizedCaseInsensitiveContains(word) }, word)
        }
    }
}

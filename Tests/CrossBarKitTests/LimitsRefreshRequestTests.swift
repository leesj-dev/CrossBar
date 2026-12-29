import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

/// A read that waits until the test lets it finish.
@MainActor
private final class HeldRuntime: DescribedRuntime {
    let card: AccountCard
    let metricDescriptors: [MetricDescriptor]
    let gate = HeldResponse()
    private(set) var refreshCount = 0

    init(account: Account) {
        card = AccountCard(account: account)
        metricDescriptors = account.metricDescriptors
    }

    func refresh() async -> Result<AccountSnapshot, RefreshFailure> {
        refreshCount += 1
        await gate.hold()
        return .success(AccountSnapshot(card: card, plan: nil, lines: [.percent("Weekly", 10)]))
    }
}

@MainActor
final class LimitsRefreshRequestTests: XCTestCase {
    func testStopDoesNotRescheduleAnUnfinishedPass() async throws {
        let (app, accounts) = await makeContainer(kinds: [.codex])
        let id = accounts[0].cardID
        app.limits.runLoop(from: .launch)
        await waitUntilReading(id)
        app.stop()
        await runtimes[id]!.gate.release()
        try await waitUntil { app.limitsStore.lastRefreshAt != nil }
        app.limits.intervalChanged()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(app.limits.nextRefreshAt)
    }

    func testPanelAndIntervalChangeLeaveRunningPassAlone() async throws {
        let defaults = isolatedDefaults()
        let (app, accounts) = await makeContainer(kinds: [.codex], defaults: defaults)
        let id = accounts[0].cardID
        let previous = Date().addingTimeInterval(-120)
        app.limitsStore.lastRefreshAt = previous
        app.limits.runLoop(from: .launch)
        defer { app.stop() }
        await waitUntilReading(id)
        app.limits.refreshIfStale()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(app.limitsStore.lastRefreshAt, previous)
        defaults.set(15, forKey: RefreshSetting.minutesKey)
        app.limits.intervalChanged()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(app.limitsStore.lastRefreshAt, previous)
        await runtimes[id]!.gate.release()
        try await waitUntil { app.limits.nextRefreshAt != nil }
        let deadline = try XCTUnwrap(app.limits.nextRefreshAt)
        XCTAssertEqual(deadline.timeIntervalSinceNow, 900, accuracy: 5)
        XCTAssertNotNil(app.limitsStore.snapshots[id])
        XCTAssertEqual(runtimes[id]!.refreshCount, 1)
    }

    func testManualRefreshKeepsTheScheduledDeadline() async throws {
        let (app, accounts) = await makeContainer(kinds: [.codex])
        await runtimes[accounts[0].cardID]!.gate.release()
        app.limits.runLoop(from: .launch)
        defer { app.stop() }
        try await waitUntil { app.limits.nextRefreshAt != nil }
        let deadline = try XCTUnwrap(app.limits.nextRefreshAt)
        try await Task.sleep(for: .milliseconds(50))
        await app.limits.refreshNow()
        XCTAssertEqual(app.limits.nextRefreshAt, deadline)
    }

    func testRefreshLoopReleasesContainer() async throws {
        weak var released: AppContainer?
        do {
            let (app, _) = await makeContainer(kinds: [])
            released = app
            app.limits.runLoop(from: .launch)
            try await waitUntil { app.limitsStore.lastRefreshAt != nil }
        }
        try await waitUntil { released == nil }
    }

    func testJoiningACancelledReadReportsSkipped() async throws {
        let (container, accounts) = await makeContainer(kinds: [.codex])
        let id = accounts[0].cardID
        let store = container.limitsStore
        let owner = Task { await store.refresh(cardID: id) }
        await waitUntilReading(id)
        let joined = Task { await store.refreshOrJoin(cardID: id) }
        try await Task.sleep(for: .milliseconds(30))
        owner.cancel()
        await runtimes[id]!.gate.release()
        let first = await owner.value
        let second = await joined.value
        XCTAssertEqual(first, .skipped)
        XCTAssertEqual(second, first)
        XCTAssertNil(store.snapshots[id])
    }

    private var runtimes: [String: HeldRuntime] = [:]

    private func makeContainer(kinds: [ProviderKind], defaults: UserDefaults? = nil) async -> (AppContainer, [Account]) {
        let defaults = defaults ?? isolatedDefaults()
        let store = AccountStore.forTesting(defaults: defaults)
        for kind in kinds { await store.added(kind: kind, label: kind.rawValue, credential: .oauth(.init(accessToken: "k"))) }
        let container = AppContainer.forTesting(accounts: store, defaults: defaults) { [weak self] account in
            let runtime = HeldRuntime(account: account)
            self?.runtimes[account.cardID] = runtime
            return runtime
        }
        return (container, store.accounts)
    }

    private func waitUntilReading(_ id: String) async {
        await runtimes[id]!.gate.waitUntilHeld()
    }

    func testRepeatedRequestsWhileOneRunsShareOneRead() async throws {
        let (container, accounts) = await makeContainer(kinds: [.antigravity])
        let id = accounts[0].cardID

        let first = Task { await container.limits.refreshForRequest(accountIDs: [id]) }
        await waitUntilReading(id)
        let repeats = (0..<3).map { _ in Task { await container.limits.refreshForRequest(accountIDs: [id]) } }
        try await Task.sleep(for: .milliseconds(50))
        await runtimes[id]!.gate.release()
        await first.value
        for task in repeats { await task.value }

        XCTAssertEqual(runtimes[id]!.refreshCount, 1)
        XCTAssertNotNil(container.limitsStore.snapshots[id])
    }

    func testARequestWaitsForARefreshTheAppAlreadyStartedInsteadOfStackingAnother() async throws {
        let (container, accounts) = await makeContainer(kinds: [.codex])
        let id = accounts[0].cardID

        let button = Task { await container.limitsStore.refresh(cardID: id, force: true) }
        await waitUntilReading(id)
        var finished = false
        let request = Task {
            await container.limits.refreshForRequest(accountIDs: [id])
            finished = true
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(finished, "the request waits for the running read")
        await runtimes[id]!.gate.release()
        _ = await button.value
        await request.value

        XCTAssertTrue(finished)
        XCTAssertEqual(runtimes[id]!.refreshCount, 1)
    }

    func testOnlyTheListedAccountsRefreshAndUnknownIDsAreIgnored() async {
        let (container, accounts) = await makeContainer(kinds: [.codex, .claude])
        let codex = accounts[0].cardID, claude = accounts[1].cardID
        for runtime in runtimes.values { await runtime.gate.release() }

        await container.limits.refreshForRequest(accountIDs: ["cursor@00000000"])
        XCTAssertEqual(runtimes[codex]!.refreshCount, 0)

        await container.limits.refreshForRequest(accountIDs: [claude, "cursor@00000000"])
        XCTAssertEqual(runtimes[codex]!.refreshCount, 0)
        XCTAssertEqual(runtimes[claude]!.refreshCount, 1)
    }

    func testARequestAfterTheLastOneFinishedReadsAgain() async {
        let (container, accounts) = await makeContainer(kinds: [.codex])
        let id = accounts[0].cardID
        await runtimes[id]!.gate.release()

        await container.limits.refreshForRequest(accountIDs: [id])
        await container.limits.refreshForRequest(accountIDs: [id])

        XCTAssertEqual(runtimes[id]!.refreshCount, 2)
    }
}

@MainActor
final class LimitsRefreshListenerTests: XCTestCase {
    func testAnswersARequestThroughTheDistributedCenter() async throws {
        let bundleID = "io.github.leesj-dev.crossbar.tests.\(UUID().uuidString)"
        var refreshed: [[String]] = []
        let listener = LimitsRefreshListener(bundleIdentifier: bundleID) { ids in refreshed.append(ids) }
        defer { listener.stop() }
        let center = DistributedNotificationCenter.default()
        let requestID = UUID().uuidString
        var states: [String] = []
        let observer = center.addObserver(
            forName: LimitsRefreshSignal.replyName(bundleIdentifier: bundleID), object: requestID, queue: .main
        ) { notification in
            let state = notification.userInfo?[LimitsRefreshSignal.stateKey] as? String ?? "?"
            MainActor.assumeIsolated { states.append(state) }
        }
        defer { center.removeObserver(observer) }

        center.postNotificationName(
            LimitsRefreshSignal.requestName(bundleIdentifier: bundleID), object: requestID,
            userInfo: [LimitsRefreshSignal.accountIDsKey: ["codex@1a2b3c4d"]], deliverImmediately: true)
        for _ in 0..<200 where states.count < 2 { try await Task.sleep(for: .milliseconds(25)) }

        XCTAssertEqual(refreshed, [["codex@1a2b3c4d"]])
        XCTAssertEqual(states, ["accepted", "finished"])
    }

    func testIgnoresARequestWithoutARequestIDOrAccountList() {
        XCTAssertNil(LimitsRefreshSignal.accountIDs(in: nil))
        XCTAssertNil(LimitsRefreshSignal.accountIDs(in: [LimitsRefreshSignal.accountIDsKey: "codex"]))
        XCTAssertEqual(LimitsRefreshSignal.accountIDs(in: [LimitsRefreshSignal.accountIDsKey: []]), [])
        let long = (0..<100).map { "codex@\($0)" }
        XCTAssertEqual(LimitsRefreshSignal.accountIDs(in: [LimitsRefreshSignal.accountIDsKey: long])?.count, 64)
    }
}

import os
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class LimitsStoreTests: XCTestCase {
    func testForcedRefreshesWaitingOnOneReadTakeTurns() async throws {
        let account = Account(kind: .codex, label: "Work")
        let vault = InMemoryCredentialVault()
        try vault.save(.oauth(.init(accessToken: "key")), for: account.id)
        let firstRead = HeldResponse()
        let active = OSAllocatedUnfairLock(initialState: (now: 0, most: 0))
        let http = RoutingHTTPClient { _ in
            active.withLock { $0.now += 1; $0.most = max($0.most, $0.now) }
            await firstRead.hold()
            try await Task.sleep(for: .milliseconds(20))
            active.withLock { $0.now -= 1 }
            return HTTPResponse(statusCode: 401, headers: [:], body: Data())
        }
        let runtime = AccountRuntime(account: account, vault: vault, http: http)
        let store = LimitsStore.forTesting([runtime], defaults: isolatedDefaults())
        let id = runtime.card.id

        let first = Task { await store.refresh(cardID: id) }
        await firstRead.waitUntilHeld()
        let forced = (0..<2).map { _ in Task { await store.refresh(cardID: id, force: true) } }
        try await Task.sleep(for: .milliseconds(50))
        await firstRead.release()
        var untracked = false
        for _ in 0..<2000 where http.requests.count < 3 || active.withLock({ $0.now }) > 0 {
            if active.withLock({ $0.now }) > 0, !store.refreshingCardIDs.contains(id) { untracked = true }
            try await Task.sleep(for: .milliseconds(1))
        }
        _ = await first.value
        for task in forced { _ = await task.value }

        XCTAssertEqual(http.requests.count, 3, "three reads of one request each")
        XCTAssertEqual(active.withLock { $0.most }, 1, "two reads of one account ran at once")
        XCTAssertFalse(untracked, "a read ran while the account was not marked refreshing")
    }

    func testAForcedRefreshWaitingOnARead429HoldsUntilRetryAfter() async throws {
        let account = Account(kind: .codex, label: "Work")
        let vault = InMemoryCredentialVault()
        try vault.save(.oauth(.init(accessToken: "key")), for: account.id)
        let firstRead = HeldResponse()
        let http = RoutingHTTPClient { _ in
            await firstRead.hold()
            return HTTPResponse(statusCode: 429, headers: ["retry-after": "600"], body: Data())
        }
        let runtime = AccountRuntime(account: account, vault: vault, http: http)
        let store = LimitsStore.forTesting([runtime], defaults: isolatedDefaults())
        let id = runtime.card.id

        let first = Task { await store.refresh(cardID: id) }
        await firstRead.waitUntilHeld()
        let forced = Task { await store.refresh(cardID: id, force: true) }
        try await Task.sleep(for: .milliseconds(50))
        await firstRead.release()
        _ = await first.value

        let outcome = await forced.value
        XCTAssertEqual(outcome, .backedOff)
        XCTAssertEqual(http.requests.count, 1, "the waiting refresh asked again inside the provider's wait")
    }

    func testAFinishedAccountShowsAndPersistsWithoutWaitingForThePass() async {
        let fast = makeRuntime("fast")
        let slowProvider = AccountCard(id: "slow", kind: .codex)
        let slowSnapshot = AccountSnapshot(cardID: slowProvider.id, displayName: slowProvider.displayName, lines: [])
        let slow = SuspendedProviderRuntime(card: slowProvider, snapshot: slowSnapshot)
        let defaults = isolatedDefaults()
        let store = LimitsStore.forTesting(
            [fast.1, slow],
            defaults: defaults
        )
        let refreshTask = Task { await store.refreshAll() }

        for _ in 0..<1_000 where !slow.didStart { await Task.yield() }
        for _ in 0..<1_000 where store.snapshots[fast.0.id] == nil { await Task.yield() }
        XCTAssertTrue(slow.didStart)
        XCTAssertNotNil(store.snapshots[fast.0.id], "a finished account shows without waiting for the pass")
        XCTAssertNotNil(AccountSnapshotCache(userDefaults: defaults, storageKey: "snapshots").load()[fast.0.id], "and its snapshot is on disk")

        slow.complete()
        await refreshTask.value
    }

    func testRefreshingSeveralAccountsStartsThemAllBeforeAnyFinishes() async {
        let cards = ["first", "second"].map { AccountCard(id: $0, kind: .codex) }
        let runtimes = cards.map {
            SuspendedProviderRuntime(card: $0, snapshot: AccountSnapshot(cardID: $0.id, displayName: $0.displayName, lines: []))
        }
        let defaults = isolatedDefaults()
        let store = LimitsStore.forTesting(
            runtimes,
            defaults: defaults
        )

        let refreshTask = Task { await store.refresh(cardIDs: cards.map(\.id), force: true) }
        for _ in 0..<1_000 where runtimes.contains(where: { !$0.didStart }) { await Task.yield() }

        XCTAssertTrue(runtimes.allSatisfy(\.didStart), "both accounts are in flight before either completes")
        XCTAssertEqual(store.refreshingCardIDs, ["first", "second"])

        for runtime in runtimes { runtime.complete() }
        let outcomes = await refreshTask.value
        XCTAssertEqual(outcomes, [.refreshed, .refreshed])
        XCTAssertTrue(store.refreshingCardIDs.isEmpty)
    }

    func testBarFractionMatchesRoundedValue() {
        for (used, value, fraction) in [
            (0.3915, "0%", 0.0), (0.6, "1%", 0.01), (99.6, "100%", 1.0)
        ] {
            let data = MetricReading(
                title: "Total usage", kind: .percent,
                used: used, limit: 100
            )
            XCTAssertEqual(data.valueText, value)
            XCTAssertEqual(data.fraction, fraction, accuracy: 0.0001)
        }
    }

    func testCreditsRenderProviderReportedCountInvariantToMeterStyle() async {
        let card = AccountCard(id: "codex", kind: .codex)
        let descriptor = MetricDescriptor.values(
            key: "credits", card: card, title: "Extra Usage", metricLabel: "Credits"
        )
        let runtime = StubRuntime(
            card: card,
            descriptors: [descriptor],
            snapshot: AccountSnapshot(
                cardID: card.id,
                displayName: card.displayName,
                lines: [.values(label: "Credits", values: CodexUsageMapper.creditValues(remaining: 1000))]
            )
        )
        let defaults = isolatedDefaults()
        let store = LimitsStore.forTesting([runtime], defaults: defaults)
        await store.refreshAll()

        store.display.meterStyle = .remaining
        let remaining = store.data(for: descriptor)
        XCTAssertFalse(remaining.isBounded)
        XCTAssertEqual(remaining.unboundedDetail, "$40")
        XCTAssertEqual(remaining.dashboardRow().mark, .value("$40"))

        store.display.meterStyle = .used
        let used = store.data(for: descriptor)
        XCTAssertEqual(used.unboundedDetail, remaining.unboundedDetail)
        XCTAssertEqual(used.dashboardRow(), remaining.dashboardRow())
    }

    func testRateLimitResetsShowsAvailableCountInDashboard() async {
        let card = AccountCard(id: "codex", kind: .codex)
        let descriptor = MetricDescriptor.values(
            key: "rateLimitResets",
            card: card,
            title: "Rate Limit Resets",
            metricLabel: "Rate Limit Resets"
        )
        let runtime = StubRuntime(
            card: card,
            descriptors: [descriptor],
            snapshot: AccountSnapshot(
                cardID: card.id,
                displayName: card.displayName,
                lines: [.values(label: "Rate Limit Resets",
                                values: [MetricValue(number: 1, kind: .count, label: "available")])]
            )
        )
        let defaults = isolatedDefaults()
        let store = LimitsStore.forTesting([runtime], defaults: defaults)
        await store.refreshAll()

        let data = store.data(for: descriptor)
        XCTAssertTrue(data.hasData)
        XCTAssertFalse(data.isBounded)
        XCTAssertEqual(data.unboundedDetail, "1 available")
        XCTAssertEqual(data.dashboardRow().mark, .value("1 available"))
    }

    func testZeroRateLimitResetsStillFlagsResetPopoverForEmptyState() async {
        let card = AccountCard(id: "codex", kind: .codex)
        let descriptor = MetricDescriptor.values(
            key: "rateLimitResets",
            card: card,
            title: "Rate Limit Resets",
            metricLabel: "Rate Limit Resets",
            showsResetExpiries: true
        )
        let runtime = StubRuntime(
            card: card,
            descriptors: [descriptor],
            snapshot: AccountSnapshot(
                cardID: card.id,
                displayName: card.displayName,
                lines: [.values(label: "Rate Limit Resets",
                                values: [MetricValue(number: 0, kind: .count, label: "available")])]
            )
        )
        let defaults = isolatedDefaults()
        let store = LimitsStore.forTesting([runtime], defaults: defaults)
        await store.refreshAll()

        let data = store.data(for: descriptor)
        XCTAssertTrue(data.showsResetExpiries)
        XCTAssertTrue(data.hasData)
        XCTAssertTrue(data.expiriesAt.isEmpty)
        XCTAssertEqual(data.resetCreditCount, 0)
        XCTAssertEqual(data.unboundedDetail, "0 available")
    }

    func testBoundedDollarAndCountTrayValuesHonorMeterStyleWithoutPercentConversion() async {
        let card = AccountCard(id: "example", kind: .claude)
        let budget = MetricDescriptor.boundedDollars(key: "budget", card: card, title: "Budget", limit: 100)
        let requests = MetricDescriptor.boundedCount(
            key: "requests",
            card: card,
            title: "Requests",
            limit: 500,
            periodDurationMs: MetricPeriod.monthMs
        )
        let runtime = StubRuntime(
            card: card,
            descriptors: [budget, requests],
            snapshot: AccountSnapshot(
                cardID: card.id,
                displayName: card.displayName,
                lines: [
                    .progress(label: "Budget", used: 12.48, limit: 20, format: .dollars),
                    .progress(label: "Requests", used: 412, limit: 500, format: .count(suffix: "requests"))
                ]
            )
        )
        let defaults = isolatedDefaults()
        let store = LimitsStore.forTesting([runtime], defaults: defaults)
        await store.refreshAll()

        store.display.meterStyle = .used
        XCTAssertEqual(store.data(for: budget).menuBarValue, "$12")
        XCTAssertEqual(store.data(for: requests).menuBarValue, "412")

        store.display.meterStyle = .remaining
        XCTAssertEqual(store.data(for: budget).menuBarValue, "$8")
        XCTAssertEqual(store.data(for: requests).menuBarValue, "88")
    }

    func testCreditsRenderAsUnboundedBalance() async {
        let card = AccountCard(id: "claude", kind: .claude)
        let descriptor = MetricDescriptor.values(
            key: "credits",
            card: card,
            title: "Credits",
            valueWord: "left"
        )
        let runtime = StubRuntime(
            card: card,
            descriptors: [descriptor],
            snapshot: AccountSnapshot(
                cardID: card.id,
                displayName: card.displayName,
                lines: [.values(label: "Credits", values: [MetricValue(number: 7_909.64, kind: .dollars)])]
            )
        )
        let defaults = isolatedDefaults()
        let store = LimitsStore.forTesting([runtime], defaults: defaults)
        await store.refreshAll()

        store.display.meterStyle = .remaining
        let remaining = store.data(for: descriptor)
        XCTAssertFalse(remaining.isBounded)
        XCTAssertEqual(remaining.unboundedDetail, "$7.9K left")

        store.display.meterStyle = .used
        let used = store.data(for: descriptor)
        XCTAssertEqual(used.unboundedDetail, remaining.unboundedDetail)
    }

    func testClaudesUncappedExtraUsageReadsCompactDollarsSpent() async throws {
        let account = Account(kind: .claude, label: "Max")
        let descriptor = try XCTUnwrap(account.metricDescriptors.first { $0.key == "extra" })
        let lines = try ClaudeUsageMapper.mapUsageResponse(HTTPResponse(
            statusCode: 200, headers: [:],
            body: Data(#"{"extra_usage":{"is_enabled":true,"used_credits":123456,"monthly_limit":null}}"#.utf8)
        ))
        let card = AccountCard(account: account)
        let runtime = StubRuntime(card: card, descriptors: [descriptor],
                                  snapshot: AccountSnapshot(card: card, plan: nil, lines: lines))
        let store = LimitsStore.forTesting([runtime], defaults: isolatedDefaults())
        await store.refreshAll()

        let data = store.data(for: descriptor)
        XCTAssertEqual(data.dashboardRow(), DashboardRowModel(label: "Extra Usage", mark: .value("$1.2K spent")))
    }

    func testClaudesExtraUsageReadsInTheBillingCurrency() async throws {
        let account = Account(kind: .claude, label: "Team")
        let descriptor = try XCTUnwrap(account.metricDescriptors.first { $0.key == "extra" })
        let card = AccountCard(account: account)
        func data(_ extra: String) async throws -> MetricReading {
            let lines = try ClaudeUsageMapper.mapUsageResponse(HTTPResponse(
                statusCode: 200, headers: [:], body: Data(#"{"extra_usage":\#(extra)}"#.utf8)
            ))
            let runtime = StubRuntime(card: card, descriptors: [descriptor],
                                      snapshot: AccountSnapshot(card: card, plan: nil, lines: lines))
            let store = LimitsStore.forTesting([runtime], defaults: isolatedDefaults())
            store.display.meterStyle = .used
            await store.refreshAll()
            return store.data(for: descriptor)
        }

        let capped = try await data(#"{"is_enabled":true,"used_credits":1234,"monthly_limit":5000,"currency":"EUR","decimal_places":2}"#)
        XCTAssertEqual(capped.meterStyleTooltip, "€37.66 left")
        XCTAssertEqual(capped.menuBarValue, "€12")

        let uncapped = try await data(#"{"is_enabled":true,"used_credits":1500,"monthly_limit":null,"currency":"JPY","decimal_places":0}"#)
        XCTAssertEqual(uncapped.dashboardRow(), DashboardRowModel(label: "Extra Usage", mark: .value("¥1.5K spent")))
    }

    func testAClaudeAccountWithNoFiveHourWindowHasNoSessionRow() async throws {
        let account = Account(kind: .claude, label: "Ultra")
        let descriptors = account.metricDescriptors
        let session = try XCTUnwrap(descriptors.first { $0.key == "session" })
        let weekly = try XCTUnwrap(descriptors.first { $0.key == "weekly" })
        let card = AccountCard(account: account)
        for body in [#"{"five_hour":null,"seven_day":{"utilization":40,"resets_at":"2099-01-01T00:00:00.000Z"}}"#,
                     #"{"seven_day":{"utilization":40,"resets_at":"2099-01-01T00:00:00.000Z"}}"#] {
            let lines = try ClaudeUsageMapper.mapUsageResponse(HTTPResponse(statusCode: 200, headers: [:], body: Data(body.utf8)))
            let runtime = StubRuntime(card: card, descriptors: [session, weekly],
                                      snapshot: AccountSnapshot(card: card, plan: "Ultra", lines: lines))
            let store = LimitsStore.forTesting([runtime], defaults: isolatedDefaults())
            await store.refreshAll()

            XCTAssertFalse(store.data(for: session).hasData, body)
            XCTAssertTrue(store.data(for: weekly).hasData, body)
        }
    }

    func testCreditValuesFloorAndClampBalance() {
        var data = MetricReading(title: "Extra Usage", kind: .dollars, used: 0, limit: nil)
        data.values = CodexUsageMapper.creditValues(remaining: 821.6)
        XCTAssertEqual(data.unboundedDetail, "$32.84")
        data.values = CodexUsageMapper.creditValues(remaining: -5)
        XCTAssertEqual(data.unboundedDetail, "$0")
    }

    private func makeRuntime(_ id: String) -> (AccountCard, StubRuntime) {
        let card = AccountCard(id: id, kind: .codex)
        return (
            card,
            StubRuntime(
                card: card,
                descriptors: [],
                snapshot: AccountSnapshot(
                    cardID: card.id,
                    displayName: card.displayName,
                    lines: [.progress(label: "Session", used: 1, limit: 100, format: .percent)]
                )
            )
        )
    }
}

@MainActor
private final class SuspendedProviderRuntime: DescribedRuntime {
    let card: AccountCard
    let metricDescriptors: [MetricDescriptor] = []
    private let snapshot: AccountSnapshot
    private(set) var didStart = false
    private var continuation: CheckedContinuation<Result<AccountSnapshot, RefreshFailure>, Never>?

    init(card: AccountCard, snapshot: AccountSnapshot) {
        self.card = card
        self.snapshot = snapshot
    }

    func refresh() async -> Result<AccountSnapshot, RefreshFailure> {
        didStart = true
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func complete() {
        continuation?.resume(returning: .success(snapshot))
        continuation = nil
    }
}

import CrossBarUsage
import XCTest
@testable import CrossBarKit

/// Counts collections and holds each one open until released, so overlap is deterministic.
private actor GatedCollector: UsageCollecting {
    private(set) var count = 0
    private(set) var requestedEvents: [Bool] = []
    private var gate: CheckedContinuation<Void, Never>?
    private var released = false
    var holdsOpen = true

    init(holdsOpen: Bool = true) { self.holdsOpen = holdsOpen }

    func collect(timeZone: TimeZone, includeEvents: Bool) async throws -> UsageReport {
        count += 1
        requestedEvents.append(includeEvents)
        if holdsOpen, !released { await withCheckedContinuation { gate = $0 } }
        return .empty
    }

    func waitUntilEntered() async { while requestedEvents.isEmpty { await Task.yield() } }
    func release() { released = true; gate?.resume(); gate = nil }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ date: Date) { current = date }
    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

@MainActor
final class UsageHistoryStoreTests: XCTestCase {
    /// Reports two fixed events, as the engine would.
    private struct FixedCollector: UsageCollecting {
        func collect(timeZone: TimeZone, includeEvents: Bool) async throws -> UsageReport {
            let events = ["2026-11-01T15:00:00Z", "2026-11-01T17:30:00Z"].map { time in
                UsageEvent(id: time, harness: .claude, timestamp: Timestamp.parse(time)!, model: "claude-opus-5-5",
                           tokens: TokenCounts(input: 10), cost: 1)
            }
            return UsageReport(
                rows: UsageRow.aggregate(events, timeZone: timeZone), events: includeEvents ? events : [],
                skipped: 0, timeZone: timeZone.identifier, updatedAt: Date())
        }
    }

    func test_storeDoesNotAskForEventsAndKeepsThePreviousReportWhenCollectThrows() async throws {
        let real = FixedCollector()
        let first = try await real.collect(timeZone: TimeZone(identifier: "UTC")!, includeEvents: false)
        XCTAssertTrue(first.events.isEmpty)
        XCTAssertFalse(first.rows.isEmpty)

        let collector = GatedCollector(holdsOpen: false)
        let store = UsageHistoryStore(collector: collector)
        await store.refresh()
        let requested = await collector.requestedEvents
        XCTAssertEqual(requested, [false])

        let live = UsageHistoryStore(collector: ThrowingAfterFirst(report: first))
        await live.refresh()
        XCTAssertEqual(live.report.rows, first.rows)
        let stamp = live.lastRefreshedAt
        await live.refresh()
        XCTAssertEqual(live.report.rows, first.rows, "previous report kept when collect throws")
        XCTAssertEqual(live.lastRefreshedAt, stamp)
        XCTAssertFalse(live.isRefreshing)
    }

    func test_costTotalFollowsTheClockAcrossMidnight() async {
        let utc = TimeZone(identifier: "UTC")!
        let start = ISO8601DateFormatter().date(from: "2026-11-11T22:00:00Z")!
        let day = CrossBarUsage.UsageDay(date: start, timeZone: utc)
        let row = UsageRow(
            harness: .claude, model: "claude-opus-5-5", hourStart: start, date: day, requests: 1,
            tokens: TokenCounts(input: 1_000_000))
        let report = UsageReport(rows: [row], events: [], skipped: 0, timeZone: "UTC", updatedAt: start)
        let clock = Clock(start)
        let store = UsageHistoryStore(
            collector: ThrowingAfterFirst(report: report), timeZone: { utc }, now: { clock.now })
        await store.refresh()
        XCTAssertEqual(store.costTotal(for: .today).slices.first?.tokenCount, 1_000_000)
        XCTAssertTrue(store.costTotal(for: .yesterday).slices.isEmpty)
        clock.advance(3 * 3600)
        store.syncClock()
        XCTAssertTrue(store.costTotal(for: .today).slices.isEmpty)
        XCTAssertEqual(store.costTotal(for: .yesterday).slices.first?.tokenCount, 1_000_000)
    }

    func test_refreshUsesTheCurrentTimeZoneEachTime() async throws {
        let zones = ["Asia/Seoul", "America/Los_Angeles"].map { TimeZone(identifier: $0)! }
        let index = Locked(0)
        let store = UsageHistoryStore(
            collector: FixedCollector(),
            timeZone: { zones[index.next() % zones.count] })
        await store.refresh()
        XCTAssertEqual(store.report.timeZone, "Asia/Seoul")
        XCTAssertEqual(store.reportTimeZone.identifier, "Asia/Seoul")
        await store.refresh()
        XCTAssertEqual(store.report.timeZone, "America/Los_Angeles")
    }

    func test_aMacCanBeChosenAndTheSessionsAlwaysCountAll() async throws {
        let now = Date(timeIntervalSince1970: 1_798_387_200)
        func part(_ session: String, _ tokens: Int) -> UsagePart {
            var part = UsagePart(start: 1_798_383_600, harness: .codex, model: "gpt-5.4", session: session)
            part.amount.requests = 1
            part.amount.tokens.input = tokens
            return part
        }
        let own = [20_814: [part("codex:a", 10)]]
        var report = UsageReport(rows: [], events: [], skipped: 0, timeZone: "UTC", updatedAt: now).adding([own])
        report.parts = own
        let defaults = isolatedDefaults()
        let utc = TimeZone(identifier: "UTC")!
        func make() -> UsageHistoryStore {
            UsageHistoryStore(collector: StubCollector(report: report), defaults: defaults, timeZone: { utc }, now: { now })
        }
        let store = make()
        let macs = [
            OtherMacUsage(id: "m2", name: "Mac mini", days: [20_814: [part("codex:a", 15), part("codex:b", 100)]]),
            OtherMacUsage(id: "m3", name: "Mac Studio", days: [20_814: [part("codex:c", 1_000)]])
        ]
        store.setOtherMacs(macs)
        XCTAssertTrue(store.report.rows.isEmpty, "nothing before this Mac was read")
        await store.refresh()
        func tokens(_ scope: UsageScope) -> Double? {
            store.scope = scope
            XCTAssertEqual(store.cachedSessionUsage(forKey: "codex:a")?.tokens, 15)
            XCTAssertEqual(store.modelsTab(metric: .total, range: .days7, hidden: []).total, store.costTotal(for: .today).slices.first?.tokenCount)
            return store.costTotal(for: .today).slices.first?.tokenCount
        }
        XCTAssertEqual(tokens(.allMacs), 1_115)
        XCTAssertEqual(tokens(.thisMac), 10)
        XCTAssertEqual(tokens(.mac("m2")), 115)

        let next = make()
        XCTAssertEqual(next.scope, .allMacs, "it isn't known yet")
        next.setOtherMacs(macs)
        XCTAssertEqual(next.scope, .mac("m2"))
        next.setOtherMacs([macs[1]])
        await next.refresh()
        XCTAssertEqual(next.scope, .allMacs)
        XCTAssertEqual(next.report.rows.first?.tokens.total, 1_010)
        next.scope = .thisMac
        next.setOtherMacs([])
        XCTAssertEqual(next.scope, .allMacs, "there is nothing to choose")
        XCTAssertEqual(next.report.rows, report.rows)
    }

    func test_concurrentRefreshRunsOnce() async {
        let collector = GatedCollector()
        let store = UsageHistoryStore(collector: collector)
        let first = Task { await store.refresh() }
        await collector.waitUntilEntered()
        XCTAssertTrue(store.isRefreshing)
        await store.refresh() // returns at once: one is in flight
        await collector.release()
        await first.value
        let count = await collector.count
        XCTAssertEqual(count, 1)
        XCTAssertFalse(store.isRefreshing)
    }

    func test_refreshIfStaleSkipsWhileFreshAndRunsOnceStale() async {
        let collector = GatedCollector(holdsOpen: false)
        let clock = Clock(Date(timeIntervalSince1970: 1_000_000))
        let store = UsageHistoryStore(collector: collector, now: { clock.now })
        await store.refreshIfStale(minimumInterval: 60)
        var count = await collector.count
        XCTAssertEqual(count, 1, "never refreshed: runs")
        clock.advance(59)
        await store.refreshIfStale(minimumInterval: 60)
        count = await collector.count
        XCTAssertEqual(count, 1, "younger than the interval: skipped")
        clock.advance(2)
        await store.refreshIfStale(minimumInterval: 60)
        count = await collector.count
        XCTAssertEqual(count, 2)
        clock.advance(1)
        await store.refresh() // an explicit refresh always runs
        count = await collector.count
        XCTAssertEqual(count, 3)
    }

    /// The Refresh button also re-reads the history, even when the last read is under a minute old.
    func test_manualRefreshAlsoRefreshesTheHistory() async {
        let collector = GatedCollector(holdsOpen: false)
        let history = UsageHistoryStore(collector: collector)
        await history.refresh()
        let defaults = isolatedDefaults()
        let container = AppContainer.forTesting(
            accounts: AccountStore(defaults: defaults, vault: InMemoryCredentialVault()),
            defaults: defaults, usageHistory: history)
        await container.refreshNow()
        let count = await collector.count
        XCTAssertEqual(count, 2)
        XCTAssertNotNil(history.lastRefreshedAt)
    }
}

private final class Locked: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int
    init(_ value: Int) { self.value = value }
    func next() -> Int { lock.withLock { defer { value += 1 }; return value } }
}

private actor ThrowingAfterFirst: UsageCollecting {
    let report: UsageReport
    private var calls = 0
    init(report: UsageReport) { self.report = report }
    func collect(timeZone: TimeZone, includeEvents: Bool) async throws -> UsageReport {
        calls += 1
        if calls > 1 { throw CancellationError() }
        return report
    }
}

private struct StubCollector: UsageCollecting {
    let report: UsageReport
    func collect(timeZone: TimeZone, includeEvents: Bool) async throws -> UsageReport { report }
}

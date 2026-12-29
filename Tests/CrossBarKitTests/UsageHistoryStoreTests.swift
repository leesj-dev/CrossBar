import CrossBarLink
import CrossBarUsage
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

/// Counts collections and holds each one open until released, so overlap is deterministic.
private actor GatedCollector: UsageCollecting {
    private(set) var count = 0
    private(set) var requestedParts: [Bool] = []
    private var gate: CheckedContinuation<Void, Never>?
    private var released = false
    var holdsOpen = true

    init(holdsOpen: Bool = true) { self.holdsOpen = holdsOpen }

    func collect(timeZone: TimeZone, parts: Bool) async throws -> UsageCollection {
        count += 1
        requestedParts.append(parts)
        if holdsOpen, !released { await withCheckedContinuation { gate = $0 } }
        return UsageCollection(report: .empty, local: LocalUsage(parts: parts ? [:] : nil))
    }

    func waitUntilEntered() async { while requestedParts.isEmpty { await Task.yield() } }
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
        func collect(timeZone: TimeZone, parts: Bool) async throws -> UsageCollection {
            let events = [
                ("2026-11-01T15:00:00Z", Date(timeIntervalSince1970: 1_793_545_200)),
                ("2026-11-01T17:30:00Z", Date(timeIntervalSince1970: 1_793_554_200))
            ].map { time, date in
                UsageEvent(id: time, harness: .claude, timestamp: date, model: "claude-opus-5-5",
                           tokens: TokenCounts(input: 10), cost: 1)
            }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let rows = events.map { event in
                let hour = calendar.dateInterval(of: .hour, for: event.timestamp)!.start
                return UsageRow(harness: event.harness, model: event.model, hourStart: hour,
                                date: UsageDay(date: hour, timeZone: timeZone), requests: 1, tokens: event.tokens,
                                cost: 1, pricedRequests: 1, pricedTokens: 10)
            }
            return UsageCollection(report: UsageReport(
                rows: rows, events: [], skipped: 0, timeZone: timeZone.identifier, updatedAt: Date()))
        }
    }

    func test_storeKeepsThePreviousReportWhenCollectThrows() async throws {
        let first = try await FixedCollector().collect(timeZone: TimeZone(identifier: "UTC")!, parts: false).report
        XCTAssertFalse(first.rows.isEmpty)

        let live = UsageHistoryStore(collector: ThrowingAfterFirst(report: first))
        await live.refresh()
        XCTAssertEqual(live.report.rows, first.rows)
        let stamp = live.lastRefreshedAt
        await live.refresh()
        XCTAssertEqual(live.report.rows, first.rows, "previous report kept when collect throws")
        XCTAssertEqual(live.lastRefreshedAt, stamp)
        XCTAssertNil(live.problem)
        XCTAssertFalse(live.isRefreshing)
    }

    func test_laterFailureKeepsTheLastGoodReport() async throws {
        let zone = TimeZone(identifier: "UTC")!
        let report = try await FixedCollector().collect(timeZone: zone, parts: false).report
        let store = UsageHistoryStore(collector: ThrowingAfterFirst(report: report, error: UsageEngineError.notFound))
        await store.refresh()
        let stamp = store.lastRefreshedAt
        await store.refresh()
        XCTAssertEqual(store.problem, .notFound)
        XCTAssertNil(store.emptyStatus)
        XCTAssertEqual(store.report.rows, report.rows)
        XCTAssertEqual(store.lastRefreshedAt, stamp)
    }

    func test_cachedUsageKeepsValidPartsBesideBadOnes() throws {
        let good = UsagePart(start: 900, harness: .codex, model: "m", session: "s")
        var bad = good
        bad.amount.tokens.output = .max
        var invalidTime = good
        invalidTime.start = .max
        var known = OtherMacsContent()
        known.usage.take(LinkUsageNews(revision: "r", days: [.init(mac: "m", day: 0, parts: [bad, good, invalidTime])]))
        let data = try JSONEncoder().encode(known)
        let decoded = try JSONDecoder().decode(OtherMacsContent.self, from: data)
        XCTAssertEqual(decoded.usage.macs["m"]?[0], [good])
        XCTAssertEqual(decoded.usage.revision, "r")
    }

    private actor FailingFirst: UsageCollecting {
        var calls = 0
        func collect(timeZone: TimeZone, parts: Bool) async throws -> UsageCollection {
            calls += 1
            if calls == 1 { throw UsageEngineError.unreadable }
            return UsageCollection(report: .empty)
        }
    }

    func test_failureIsVisibleUntilRecovery() async {
        let store = UsageHistoryStore(collector: FailingFirst())
        await store.refresh()
        XCTAssertEqual(store.problem, .unreadable)
        XCTAssertEqual(store.emptyStatus, "Couldn’t read local history")
        XCTAssertNil(store.lastRefreshedAt)
        await store.refresh()
        XCTAssertNil(store.problem)
        XCTAssertNil(store.emptyStatus)
        XCTAssertNotNil(store.lastRefreshedAt)
    }

    func test_firstFailureStillShowsOtherMacsInTheLocalZone() async {
        let zone = TimeZone(identifier: "Asia/Seoul")!
        let store = UsageHistoryStore(collector: FailingFirst(), timeZone: { zone })
        var part = UsagePart(start: 1_798_383_600, harness: .codex, model: "m", session: "codex:s")
        part.amount.requests = 1
        part.amount.tokens.input = 12
        let mac = OtherMacUsage(id: "m", name: "mini", days: [20_814: [part]])
        var changes = 0
        store.didChange = { changes += 1 }
        store.setOtherMacs([mac])
        XCTAssertTrue(store.report.rows.isEmpty)
        await store.refresh()
        XCTAssertEqual(store.report.rows.first?.date.rawValue, "2026-12-28")
        XCTAssertEqual(store.reportTimeZone, zone)
        XCTAssertNil(store.lastRefreshedAt)
        XCTAssertNil(store.local.parts)
        XCTAssertEqual(changes, 0)
        XCTAssertTrue(store.lacksThisMac)
        XCTAssertEqual(store.emptyStatus, "Couldn’t read local history", "for a period in which the others have nothing")
        store.scope = .thisMac
        await store.combined()
        XCTAssertTrue(store.report.rows.isEmpty)
        store.scope = .mac("m")
        await store.combined()
        XCTAssertEqual(store.report.rows.first?.tokens.total, 12)
        XCTAssertFalse(store.lacksThisMac)
        XCTAssertNil(store.emptyStatus)
        store.setOtherMacs([])
        XCTAssertTrue(store.report.rows.isEmpty)
        store.setOtherMacs([mac])
        await store.combined()
        XCTAssertEqual(store.report.rows.first?.date.rawValue, "2026-12-28")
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
        let report = UsageReport(rows: [], events: [], skipped: 0, timeZone: "UTC", updatedAt: now).adding([own], ownParts: [:])
        let defaults = isolatedDefaults()
        let utc = TimeZone(identifier: "UTC")!
        func make() -> UsageHistoryStore {
            UsageHistoryStore(collector: StubCollector(report: report, parts: own), defaults: defaults, timeZone: { utc }, now: { now })
        }
        let store = make()
        let macs = [
            OtherMacUsage(id: "m2", name: "Mac mini", days: [20_814: [part("codex:a", 15), part("codex:b", 100)]]),
            OtherMacUsage(id: "m3", name: "Mac Studio", days: [20_814: [part("codex:c", 1_000)]])
        ]
        store.setOtherMacs(macs)
        XCTAssertTrue(store.report.rows.isEmpty, "nothing before this Mac was read")
        await store.refresh()
        func tokens(_ scope: UsageScope) async -> Double? {
            store.scope = scope
            await store.combined()
            XCTAssertEqual(store.cachedSessionUsage(forKey: "codex:a")?.tokens, 15)
            XCTAssertEqual(store.modelsTab(metric: .total, range: .days7, hidden: []).total, store.costTotal(for: .today).slices.first?.tokenCount)
            return store.costTotal(for: .today).slices.first?.tokenCount
        }
        let allTokens = await tokens(.allMacs)
        XCTAssertEqual(allTokens, 1_115)
        store.scope = .thisMac
        XCTAssertEqual(store.report.rows, report.rows, "there is nothing to add up")
        let thisTokens = await tokens(.thisMac)
        XCTAssertEqual(thisTokens, 10)
        let miniTokens = await tokens(.mac("m2"))
        XCTAssertEqual(miniTokens, 115)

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

    func test_thePartsAreReadOnlyWhileSomethingNeedsThem() async {
        let collector = GatedCollector(holdsOpen: false)
        let store = UsageHistoryStore(collector: collector)
        await store.refresh()
        XCTAssertNil(store.local.parts)

        // Another Mac tells its usage, which takes this Mac's parts to add up.
        store.setOtherMacs([OtherMacUsage(id: "m", name: "mini", days: [:])])
        while store.local.parts == nil || store.isRefreshing { await Task.yield() }

        store.setOtherMacs([])
        store.sharesUsage = { true }
        await store.refresh()
        store.sharesUsage = { false }
        await store.refresh()
        let requested = await collector.requestedParts
        XCTAssertEqual(requested, [false, true, true, false])
    }

    func test_partsNeededWhileTheHistoryIsReadAreReadRightAfter() async {
        let collector = GatedCollector()
        let store = UsageHistoryStore(collector: collector)
        let first = Task { await store.refresh() }
        await collector.waitUntilEntered()
        store.sharesUsage = { true }
        await collector.release()
        await first.value
        let requested = await collector.requestedParts
        XCTAssertEqual(requested, [false, true])
        XCTAssertNotNil(store.local.parts)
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
            accounts: AccountStore.forTesting(defaults: defaults),
            defaults: defaults, usageHistory: history)
        await container.limits.refreshNow()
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
    let error: any Error
    init(report: UsageReport, error: any Error = CancellationError()) {
        self.report = report
        self.error = error
    }
    func collect(timeZone: TimeZone, parts: Bool) async throws -> UsageCollection {
        calls += 1
        if calls > 1 { throw error }
        return UsageCollection(report: report)
    }
}

private struct StubCollector: UsageCollecting {
    let report: UsageReport
    let parts: [Int: [UsagePart]]
    func collect(timeZone: TimeZone, parts _: Bool) async throws -> UsageCollection {
        UsageCollection(report: report, local: LocalUsage(parts: parts))
    }
}

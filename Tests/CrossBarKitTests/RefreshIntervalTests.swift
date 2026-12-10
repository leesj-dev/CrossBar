import XCTest
@testable import CrossBarKit

@MainActor
final class RefreshIntervalTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let provider = Provider(id: "test", kind: .claude)

    func testRefreshEveryDefaultsToFiveMinutesAndKeepsAChoice() {
        let defaults = isolatedDefaults()
        XCTAssertEqual(RefreshSetting.minutes(in: defaults), 5)
        XCTAssertEqual(RefreshSetting.interval(in: defaults), 300)

        defaults.set(15, forKey: RefreshSetting.minutesKey)
        XCTAssertEqual(RefreshSetting.interval(in: defaults), 900)

        defaults.set(7, forKey: RefreshSetting.minutesKey)
        XCTAssertEqual(RefreshSetting.minutes(in: defaults), 5, "a value that isn't a choice falls back to the default")
    }

    func testOpeningThePanelRefreshesOnlyLimitsOverAMinuteOld() {
        XCTAssertFalse(RefreshSetting.panelOpenNeedsRefresh(lastRefreshAt: nil, now: start))
        XCTAssertFalse(RefreshSetting.panelOpenNeedsRefresh(lastRefreshAt: start.addingTimeInterval(-60), now: start))
        XCTAssertTrue(RefreshSetting.panelOpenNeedsRefresh(lastRefreshAt: start.addingTimeInterval(-61), now: start))
    }

    func testTheStoreKeepsSnapshotsYoungerThanTheChosenInterval() async {
        let clock = TestClock(start)
        let runtime = makeRuntime()
        let defaults = isolatedDefaults()
        defaults.set(1, forKey: RefreshSetting.minutesKey)
        let store = WidgetDataStore.forTesting([runtime], defaults: defaults, now: { clock.now })

        await store.refreshAll()
        clock.set(start.addingTimeInterval(59))
        await store.refreshAll()
        XCTAssertEqual(runtime.refreshCount, 1)

        clock.set(start.addingTimeInterval(60))
        await store.refreshAll()
        XCTAssertEqual(runtime.refreshCount, 2, "a one-minute interval reads again after a minute")
    }

    func testAMaxAgeRefreshReadsSnapshotsOlderThanItWithinTheInterval() async {
        let clock = TestClock(start)
        let runtime = makeRuntime()
        let store = WidgetDataStore.forTesting([runtime], defaults: isolatedDefaults(), now: { clock.now })

        await store.refreshAll()
        clock.set(start.addingTimeInterval(30))
        await store.refreshAll(maxAge: 60)
        XCTAssertEqual(runtime.refreshCount, 1, "a snapshot under the max age is kept")

        clock.set(start.addingTimeInterval(90))
        await store.refreshAll()
        XCTAssertEqual(runtime.refreshCount, 1, "the five-minute interval keeps it")
        await store.refreshAll(maxAge: 60)
        XCTAssertEqual(runtime.refreshCount, 2, "the max age reads it again")
        XCTAssertEqual(store.lastRefreshAt, clock.now)
    }

    func testAMaxAgeRefreshStillWaitsOutAFailureBackoff() async {
        let clock = TestClock(start)
        let failure = Result<ProviderSnapshot, RefreshFailure>.failure(RefreshFailure(error: ProviderError.requestFailed(500)))
        let runtime = StubRuntime(provider: provider, descriptors: [descriptor], results: [failure, ok()])
        let store = WidgetDataStore.forTesting([runtime], defaults: isolatedDefaults(), now: { clock.now })

        await store.refreshAll()
        clock.set(start.addingTimeInterval(120))
        await store.refreshAll(maxAge: 60)
        XCTAssertEqual(runtime.refreshCount, 1, "the panel opening doesn't skip the backoff")

        clock.set(start.addingTimeInterval(RefreshSetting.failureBackoffBase))
        await store.refreshAll(maxAge: 60)
        XCTAssertEqual(runtime.refreshCount, 2)
    }

    func testManualProviderRefreshesWhenIncludeManualIsSetAndRespectsMaxAgeAndBackoff() async {
        let clock = TestClock(start)
        let agProvider = Provider(id: "ag", kind: .antigravity, antigravityProfileID: UUID())
        let agDescriptor = WidgetDescriptor(
            provider: agProvider, key: "geminiPro", metricLabel: "Gemini Pro",
            sample: WidgetData(title: "Gemini Pro", kind: .percent, used: 0, limit: 100)
        )
        let failure = Result<ProviderSnapshot, RefreshFailure>.failure(RefreshFailure(error: ProviderError.requestFailed(500)))
        let okSnapshot = Result<ProviderSnapshot, RefreshFailure>.success(ProviderSnapshot(
            providerID: agProvider.id, displayName: agProvider.displayName,
            lines: [.progress(label: "Gemini Pro", used: 20, limit: 100, format: .percent)],
            refreshedAt: start
        ))
        let runtime = StubRuntime(provider: agProvider, descriptors: [agDescriptor], results: [okSnapshot, failure, okSnapshot])
        let store = WidgetDataStore.forTesting([runtime], defaults: isolatedDefaults(), now: { clock.now })

        await store.refreshAll(maxAge: 60)
        XCTAssertEqual(runtime.refreshCount, 0, "background/scheduled passes skip manual-only providers")

        await store.refreshAll(includeManual: true, maxAge: 60)
        XCTAssertEqual(runtime.refreshCount, 1, "panel open refreshes manual-only provider when no snapshot exists")

        clock.set(start.addingTimeInterval(30))
        await store.refreshAll(includeManual: true, maxAge: 60)
        XCTAssertEqual(runtime.refreshCount, 1, "panel open keeps a snapshot younger than maxAge")

        clock.set(start.addingTimeInterval(61))
        await store.refreshAll(includeManual: true, maxAge: 60)
        XCTAssertEqual(runtime.refreshCount, 2, "panel open refreshes again once snapshot exceeds maxAge")

        clock.set(start.addingTimeInterval(180))
        await store.refreshAll(includeManual: true, maxAge: 60)
        XCTAssertEqual(runtime.refreshCount, 2, "panel open still respects failure backoff")
    }

    private var descriptor: WidgetDescriptor {
        WidgetDescriptor(
            provider: provider, key: "weekly", metricLabel: "Weekly quota",
            sample: WidgetData(title: "Weekly", kind: .percent, used: 0, limit: 100)
        )
    }

    private func ok() -> Result<ProviderSnapshot, RefreshFailure> {
        .success(ProviderSnapshot(
            providerID: provider.id, displayName: provider.displayName,
            lines: [.progress(label: "Weekly quota", used: 12, limit: 100, format: .percent)],
            refreshedAt: start
        ))
    }

    private func makeRuntime() -> StubRuntime {
        StubRuntime(provider: provider, descriptors: [descriptor], results: [ok()])
    }
}

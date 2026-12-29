import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class StalenessLabelTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testFreshSnapshotsAndFutureClockSkewHaveNoStalenessLabel() {
        for offset in [0.0, -300, -599, 3_600] {
            let store = makeStore()
            store.snapshots["devin"] = snapshot(refreshedAt: now.addingTimeInterval(offset))
            XCTAssertNil(store.stalenessHint(for: "devin"), "offset: \(offset)")
        }
    }

    func testSnapshotExactlyAtThresholdIsStale() {
        let store = makeStore()
        store.snapshots["devin"] = snapshot(refreshedAt: now.addingTimeInterval(-600))
        XCTAssertNotNil(store.stalenessHint(for: "devin"))
    }

    func testFailingRefreshKeepsFossilButLabelsItStale() async {
        let card = AccountCard(id: "devin", kind: .claude)
        let descriptor = MetricDescriptor(
            card: card, key: "weekly", metricLabel: "Weekly quota",
            sample: MetricReading(title: "Weekly", kind: .percent, used: 0, limit: 100)
        )
        let runtime = StubRuntime(
            card: card,
            descriptors: [descriptor],
            failure: RefreshFailure(message: "Not logged in", kind: .refused)
        )
        let store = LimitsStore.forTesting([runtime], defaults: isolatedDefaults(), now: { self.now })
        store.snapshots["devin"] = snapshot(refreshedAt: now.addingTimeInterval(-3 * 60 * 60))

        await store.refreshAll()

        XCTAssertEqual(runtime.refreshCount, 1)
        XCTAssertEqual(store.plan(for: "devin"), "Team 5x", "stale-while-revalidate keeps the last good snapshot")
        XCTAssertNotNil(store.errorMessage(for: "devin"), "the failed refresh still raises the warning")
        XCTAssertEqual(store.stalenessHint(for: "devin"), "Last updated 3h ago",
                       "the fossil is now visibly labelled as old")
    }

    private func snapshot(refreshedAt: Date) -> AccountSnapshot {
        AccountSnapshot(
            cardID: "devin", displayName: "Devin", plan: "Team 5x",
            lines: [.progress(label: "Weekly quota", used: 40, limit: 100, format: .percent)],
            refreshedAt: refreshedAt
        )
    }

    private func makeStore() -> LimitsStore {
        let card = AccountCard(id: "devin", kind: .claude)
        let descriptor = MetricDescriptor(
            card: card, key: "weekly", metricLabel: "Weekly quota",
            sample: MetricReading(title: "Weekly", kind: .percent, used: 0, limit: 100)
        )
        let runtime = StubRuntime(card: card, descriptors: [descriptor],
                                  snapshot: snapshot(refreshedAt: now))
        return LimitsStore.forTesting([runtime], defaults: isolatedDefaults(), now: { self.now })
    }
}

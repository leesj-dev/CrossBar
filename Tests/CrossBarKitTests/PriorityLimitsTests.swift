import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class PriorityLimitsTests: XCTestCase {
    func testMovingOneLevelOntoOrPastTheOtherPushesTheOtherAStep() {
        var limits = PriorityLimits.standard
        limits.critical = 25
        limits.warning = 20
        XCTAssertEqual([limits.warning, limits.critical], [20, 15], "Warning at or under Critical drops Critical to Warning - 5")
        limits.critical = 25
        XCTAssertEqual([limits.warning, limits.critical], [30, 25], "Critical at or over Warning raises Warning to Critical + 5")

        let badSave = PriorityLimits(warning: 20, critical: 25)
        XCTAssertEqual([badSave.warning, badSave.critical], [20, 15])
        let outOfRange = PriorityLimits(warning: 90, critical: 2)
        XCTAssertEqual([outOfRange.warning, outOfRange.critical], [70, 5])
    }

    func testRaisingWarningTo45TurnsALimitWith40PercentLeftOrange() async {
        let card = AccountCard(id: "test", kind: .claude)
        let descriptor = MetricDescriptor(
            card: card, key: "weekly", metricLabel: "Weekly",
            sample: MetricReading(title: "Weekly", kind: .percent, used: 0, limit: 100)
        )
        let snapshot = AccountSnapshot(
            cardID: card.id, displayName: card.displayName,
            lines: [.progress(label: "Weekly", used: 60, limit: 100, format: .percent, resetsAt: nil, periodDurationMs: nil)]
        )
        let defaults = isolatedDefaults()
        let store = LimitsStore.forTesting(
            [StubRuntime(card: card, descriptors: [descriptor], snapshot: snapshot)], defaults: defaults
        )
        await store.refreshAll(force: true)
        XCTAssertEqual(store.data(for: descriptor).severity, .normal)

        store.display.priorityLimits.warning = 45

        XCTAssertEqual(store.data(for: descriptor).severity, .warning)
        XCTAssertEqual(DisplaySettings(defaults: defaults).priorityLimits.warning, 45, "the choice is saved")
    }
}

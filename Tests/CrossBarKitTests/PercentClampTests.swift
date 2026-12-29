import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class PercentClampTests: XCTestCase {
    func testOutOfRangePercentSamplesClampAcrossEveryRenderingPath() async {
        for (suite, raw, clamped) in [("negative", -5.0, 0.0), ("over", 130.0, 100.0)] {
            let (store, descriptor) = await makePercentStore(used: raw)
            let usedText = "\(Int(clamped))%"
            let remainingText = "\(100 - Int(clamped))%"

            for (mode, value) in [
                (MeterStyle.remaining, remainingText),
                (.used, usedText)
            ] {
                store.display.meterStyle = mode
                let data = store.data(for: descriptor)
                XCTAssertEqual(data.used, clamped, suite)
                XCTAssertEqual(data.valueText, value, suite)
                XCTAssertEqual(
                    data.dashboardRow().mark,
                    .bar(
                        fill: mode == .remaining ? 1 - clamped / 100 : clamped / 100,
                        severity: clamped == 100 ? .critical : .normal,
                        value: value, reset: nil, isUsedUp: clamped == 100),
                    suite)
                XCTAssertEqual(data.menuBarValue, value, suite)
            }
        }
    }

    private func makePercentStore(used: Double) async -> (LimitsStore, MetricDescriptor) {
        let card = AccountCard(id: "test", kind: .codex)
        let descriptor = MetricDescriptor.percent(key: "metric", card: card, title: "Metric")
        let runtime = StubRuntime(
            card: card,
            descriptors: [descriptor],
            snapshot: AccountSnapshot(
                cardID: card.id,
                displayName: card.displayName,
                lines: [.progress(label: "Metric", used: used, limit: 100, format: .percent)]
            )
        )
        let defaults = isolatedDefaults()
        let store = LimitsStore.forTesting([runtime], defaults: defaults)
        await store.refreshAll()
        return (store, descriptor)
    }
}

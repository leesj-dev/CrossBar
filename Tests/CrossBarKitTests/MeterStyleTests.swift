import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class MeterStyleTests: XCTestCase {
    func testMeterStyleFlipsEveryBoundedFormat() async {
        struct Case {
            let name: String, format: ProgressFormat
            let used: Double, limit: Double
            let remaining: String, consumed: String
        }
        let cases = [
            Case(name: "percent", format: .percent, used: 80, limit: 100, remaining: "20%", consumed: "80%"),
            Case(name: "dollars", format: .dollars, used: 80, limit: 100, remaining: "$20", consumed: "$80"),
            Case(name: "count", format: .count(suffix: "credits"), used: 320, limit: 1_000, remaining: "680", consumed: "320")
        ]

        for item in cases {
            let (store, descriptor) = makeStore(
                format: item.format, used: item.used, limit: item.limit
            )
            await store.refreshAll()

            let remaining = store.data(for: descriptor)
            XCTAssertEqual(remaining.valueText, item.remaining, item.name)
            XCTAssertEqual(barValue(remaining.dashboardRow()), item.remaining, item.name)
            XCTAssertEqual(remaining.fraction, 1 - item.used / item.limit, accuracy: 0.0001, item.name)

            store.display.meterStyle = .used
            let used = store.data(for: descriptor)
            XCTAssertEqual(used.valueText, item.consumed, item.name)
            XCTAssertEqual(barValue(used.dashboardRow()), item.consumed, item.name)
            XCTAssertEqual(used.fraction, item.used / item.limit, accuracy: 0.0001, item.name)
        }
    }

    func testMeterStylePersistsAcrossStoreInstances() {
        let defaults = isolatedDefaults()

        let store = LimitsStore.forTesting([], defaults: defaults)
        XCTAssertEqual(store.display.meterStyle, .remaining)

        store.display.meterStyle = .used

        let reloaded = LimitsStore.forTesting([], defaults: defaults)
        XCTAssertEqual(reloaded.display.meterStyle, .used)
    }

    private func barValue(_ row: DashboardRowModel) -> String? {
        guard case .bar(_, _, let value, _, _) = row.mark else { return nil }
        return value
    }

    private func makeStore(
        format: ProgressFormat,
        used: Double,
        limit: Double
    ) -> (LimitsStore, MetricDescriptor) {
        let card = AccountCard(id: "test", kind: .codex)
        let descriptor = MetricDescriptor(
            card: card,
            key: "metric",
            metricLabel: "Metric",
            sample: MetricReading(
                title: "Metric",
                kind: format.metricKind,
                used: used,
                limit: limit
            )
        )
        let runtime = StubRuntime(
            card: card,
            descriptors: [descriptor],
            snapshot: AccountSnapshot(
                cardID: card.id,
                displayName: card.displayName,
                lines: [.progress(label: "Metric", used: used, limit: limit, format: format)]
            )
        )
        let store = LimitsStore.forTesting([runtime], defaults: isolatedDefaults())
        return (store, descriptor)
    }
}

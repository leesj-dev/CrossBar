import XCTest
@testable import CrossBarKit

final class ProviderSnapshotCacheTests: XCTestCase {
    private func snapshot(_ id: String, used: Double, now: Date) -> ProviderSnapshot {
        ProviderSnapshot(
            providerID: id,
            displayName: id.capitalized,
            lines: [.progress(label: "Session", used: used, limit: 100, format: .percent)],
            refreshedAt: now
        )
    }

    func testEverySaveReachesDisk() {
        let defaults = isolatedDefaults()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        ProviderSnapshotCache(userDefaults: defaults, storageKey: "k").save([
            "alpha": snapshot("alpha", used: 10, now: now),
            "beta": snapshot("beta", used: 20, now: now),
        ])

        let reloaded = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k").load()
        XCTAssertEqual(reloaded["alpha"]?.lines.first, .progress(label: "Session", used: 10, limit: 100, format: .percent))
        XCTAssertEqual(reloaded["beta"]?.lines.first, .progress(label: "Session", used: 20, limit: 100, format: .percent))
        XCTAssertEqual(reloaded["alpha"]?.refreshedAt, now)
    }

    func testASnapshotSavedWithCodexUsageHistoryDetailsStillLoads() throws {
        let defaults = isolatedDefaults()
        let line = MetricLine.progress(label: "Session", used: 10, limit: 100, format: .percent)
        ProviderSnapshotCache(userDefaults: defaults, storageKey: "k")
            .save(["codex@abc": ProviderSnapshot(providerID: "codex@abc", displayName: "ChatGPT", lines: [line])])
        // Wire format while the Codex card read ChatGPT's usage history: range details saved beside the lines.
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(defaults.data(forKey: "k"))) as? [String: Any])
        var snapshots = try XCTUnwrap(saved["snapshots"] as? [String: Any])
        var codex = try XCTUnwrap(snapshots["codex@abc"] as? [String: Any])
        codex["usageBreakdowns"] = ["yesterday": ["window": ["yesterday": [:]], "totals": ["values": ["tokens": 4200]]]]
        snapshots["codex@abc"] = codex
        saved["snapshots"] = snapshots
        defaults.set(try JSONSerialization.data(withJSONObject: saved), forKey: "k")

        let snapshot = try XCTUnwrap(ProviderSnapshotCache(userDefaults: defaults, storageKey: "k").load()["codex@abc"])
        XCTAssertEqual(snapshot.lines, [line])
    }
}

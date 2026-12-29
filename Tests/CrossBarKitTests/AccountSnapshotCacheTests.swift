import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

final class AccountSnapshotCacheTests: XCTestCase {
    private func snapshot(_ id: String, used: Double, now: Date) -> AccountSnapshot {
        AccountSnapshot(
            cardID: id,
            displayName: id.capitalized,
            lines: [.progress(label: "Session", used: used, limit: 100, format: .percent)],
            refreshedAt: now
        )
    }

    func testEverySaveReachesDisk() {
        let defaults = isolatedDefaults()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        AccountSnapshotCache(userDefaults: defaults, storageKey: "k").save([
            "alpha": snapshot("alpha", used: 10, now: now),
            "beta": snapshot("beta", used: 20, now: now)
        ])

        let reloaded = AccountSnapshotCache(userDefaults: defaults, storageKey: "k").load()
        XCTAssertEqual(reloaded["alpha"]?.lines.first, .progress(label: "Session", used: 10, limit: 100, format: .percent))
        XCTAssertEqual(reloaded["beta"]?.lines.first, .progress(label: "Session", used: 20, limit: 100, format: .percent))
        XCTAssertEqual(reloaded["alpha"]?.refreshedAt, now)
    }

    /// `crossbar` and the app can be of different versions, and both read what is stored here.
    func testTheStoredFieldsKeepTheirNames() throws {
        let defaults = isolatedDefaults()
        AccountSnapshotCache(userDefaults: defaults).save(["alpha": snapshot("alpha", used: 10, now: Date(timeIntervalSince1970: 1_800_000_000))])
        let data = try XCTUnwrap(defaults.data(forKey: "crossbar.providerSnapshots.v12"))
        let stored = try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: data), options: .sortedKeys)
        XCTAssertEqual(String(decoding: stored, as: UTF8.self), """
        {"snapshots":{"alpha":{"displayName":"Alpha","lines":[{"progress":{"format":{"percent":{}},"label":"Session","limit":100,"used":10}}],\
        "providerID":"alpha","refreshedAt":"2027-01-15T08:00:00Z"}}}
        """)
    }

    func testASnapshotSavedWithCodexUsageHistoryDetailsStillLoads() throws {
        let defaults = isolatedDefaults()
        let line = MetricLine.progress(label: "Session", used: 10, limit: 100, format: .percent)
        AccountSnapshotCache(userDefaults: defaults, storageKey: "k")
            .save(["codex@abc": AccountSnapshot(cardID: "codex@abc", displayName: "ChatGPT", lines: [line])])
        // Wire format while the Codex card read ChatGPT's usage history: range details saved beside the lines.
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(defaults.data(forKey: "k"))) as? [String: Any])
        var snapshots = try XCTUnwrap(saved["snapshots"] as? [String: Any])
        var codex = try XCTUnwrap(snapshots["codex@abc"] as? [String: Any])
        codex["usageBreakdowns"] = ["yesterday": ["window": ["yesterday": [:]], "totals": ["values": ["tokens": 4200]]]]
        snapshots["codex@abc"] = codex
        saved["snapshots"] = snapshots
        defaults.set(try JSONSerialization.data(withJSONObject: saved), forKey: "k")

        let snapshot = try XCTUnwrap(AccountSnapshotCache(userDefaults: defaults, storageKey: "k").load()["codex@abc"])
        XCTAssertEqual(snapshot.lines, [line])
    }
}

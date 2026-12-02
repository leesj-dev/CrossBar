import XCTest
@testable import CrossBarKit

/// A balance shows at $0. Extra Usage shows while the provider has it on, even at $0, and hides while it is off.
@MainActor
final class ZeroBalanceAndExtraUsageTests: XCTestCase {
    private func shownRow(_ kind: ProviderKind, _ lines: [MetricLine], key: String) async -> WidgetData? {
        let account = Account(kind: kind, label: kind.displayName)
        let provider = AccountProviderRuntime.provider(for: account)
        let descriptors = AccountProviderRuntime.widgetDescriptors(for: account)
        let runtime = StubRuntime(provider: provider, descriptors: descriptors,
                                  snapshot: ProviderSnapshot(provider: provider, plan: nil, lines: lines))
        let store = WidgetDataStore.forTesting([runtime], defaults: isolatedDefaults())
        await store.refreshAll()
        return store.accounts(in: [ProviderMetrics(provider: provider, metrics: descriptors)])
            .flatMap(\.lines).first { $0.descriptor.key == key }?.data
    }

    private func json(_ text: String) throws -> [String: Any] {
        try XCTUnwrap(ProviderParse.jsonObject(Data(text.utf8)))
    }

    func testClaudeExtraUsageHidesWhenOffAndShowsZeroSpentWhenOn() async throws {
        func lines(_ extra: String) throws -> [MetricLine] {
            try ClaudeUsageMapper.mapUsageResponse(.json(#"{"five_hour":{"utilization":10},"extra_usage":\#(extra)}"#))
        }
        let off = await shownRow(.claude, try lines(#"{"is_enabled":false,"monthly_limit":null,"used_credits":null}"#), key: "extra")
        XCTAssertNil(off)

        let on = await shownRow(.claude, try lines(#"{"is_enabled":true,"monthly_limit":null,"used_credits":0}"#), key: "extra")
        XCTAssertEqual(on?.unboundedDetail, "$0 spent")

        let capped = await shownRow(.claude, try lines(#"{"is_enabled":true,"monthly_limit":5000,"used_credits":0}"#), key: "extra")
        XCTAssertEqual(capped?.limit, 50)
        XCTAssertEqual(capped?.used, 0)
    }

    func testBalancesShowAtZero() async throws {
        let usage = HTTPResponse.json(#"{"credits":{"has_credits":true,"balance":"0"}}"#)
        let lines = try CodexUsageMapper.mapUsageResponse(usage).lines
        let balance = await shownRow(.codex, lines, key: "credits")
        XCTAssertEqual(balance?.unboundedDetail, "$0")
    }
}

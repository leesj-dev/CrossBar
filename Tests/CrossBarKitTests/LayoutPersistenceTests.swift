import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class LayoutPersistenceTests: XCTestCase {
    func testALayoutWithStarsAndHiddenMetricsKeepsItsHiddenMetrics() throws {
        let defaults = isolatedDefaults()
        let saved: [String: Any] = [
            "hiddenMetricIDs": ["claude.weekly", "claude.extra"],
            "pinnedMetricIDs": ["claude.session", "codex.session"],
            "providerOrder": ["codex", "claude", "claude2"],
            "metricOrderByProvider": ["claude": ["claude.today", "claude.session"]],
            "seededProviderIDs": ["claude", "codex", "claude2"]
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: saved), forKey: LayoutPersistence.key)

        let store = LayoutStore(registry: .mock, defaults: defaults)

        XCTAssertEqual(store.orderedCards().map(\.id), ["codex", "claude", "claude2"], "the provider order survives")
        XCTAssertEqual(store.orderedSupportedMetrics(for: "claude").prefix(2).map(\.id), ["claude.today", "claude.session"], "the metric order survives")
        XCTAssertEqual(Set(MockData.descriptors.map(\.id)).subtracting(store.visibleDescriptors.map(\.id)), ["claude.weekly", "claude.extra"],
                       "a metric saved as hidden stays hidden")
    }

    func testALayoutSavedWithoutHiddenMetricsStillLoads() throws {
        let defaults = isolatedDefaults()
        let saved: [String: Any] = [
            "providerOrder": ["codex", "claude", "claude2"],
            "metricOrderByProvider": ["claude": ["claude.today", "claude.session"]],
            "seededProviderIDs": ["claude", "codex", "claude2"]
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: saved), forKey: LayoutPersistence.key)

        let store = LayoutStore(registry: .mock, defaults: defaults)

        XCTAssertEqual(store.orderedCards().map(\.id), ["codex", "claude", "claude2"])
        XCTAssertEqual(store.orderedSupportedMetrics(for: "claude").prefix(2).map(\.id), ["claude.today", "claude.session"])
        XCTAssertEqual(Set(store.visibleDescriptors.map(\.id)), Set(MockData.descriptors.map(\.id)))
    }
}

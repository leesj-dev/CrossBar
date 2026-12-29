import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class LayoutStoreTests: XCTestCase {
    func testUndoWalksBackMultipleSteps() {
        let store = makeStore()
        let metricsBefore = store.orderedSupportedMetrics(for: "claude").map(\.id)
        let providersBefore = store.orderedCards().map(\.id)
        XCTAssertTrue(store.reorderMetric(dragged: "claude.today", target: "claude.session", in: "claude"))
        let metricsAfter = store.orderedSupportedMetrics(for: "claude").map(\.id)
        XCTAssertNotEqual(metricsAfter, metricsBefore)
        XCTAssertTrue(store.reorderCard(dragged: "claude2", target: "claude"))
        XCTAssertNotEqual(store.orderedCards().map(\.id), providersBefore)

        XCTAssertTrue(store.undo())
        XCTAssertEqual(store.orderedCards().map(\.id), providersBefore)
        XCTAssertEqual(store.orderedSupportedMetrics(for: "claude").map(\.id), metricsAfter)

        XCTAssertTrue(store.undo())
        XCTAssertEqual(store.orderedSupportedMetrics(for: "claude").map(\.id), metricsBefore)

        XCTAssertFalse(store.canUndo)
        XCTAssertFalse(store.undo())
    }

    func testAnAccountChangeThatKeepsEveryCardKeepsUndo() {
        let store = makeStore()
        let orderBefore = store.orderedSupportedMetrics(for: "claude2").map(\.id)
        XCTAssertTrue(store.reorderMetric(dragged: "claude2.today", target: "claude2.usage", in: "claude2"))

        store.apply(registry: store.registry)

        XCTAssertTrue(store.undo(), "renaming an account keeps the layout's undo history")
        XCTAssertEqual(store.orderedSupportedMetrics(for: "claude2").map(\.id), orderBefore)
    }

    func testUndoStackIsCappedAtMaxDepth() {
        let store = makeStore()
        for _ in 0..<(LayoutStore.maxUndoDepth + 10) {
            XCTAssertTrue(store.reorderMetric(dragged: "claude.weekly", target: "claude.session", in: "claude"))
        }
        var steps = 0
        while store.undo() { steps += 1 }
        XCTAssertEqual(steps, LayoutStore.maxUndoDepth)
    }

    func testNoOpActionDoesNotRecordUndoStep() {
        let store = makeStore()
        store.reorderMetric(dragged: "claude.weekly", target: "claude.weekly", in: "claude")

        XCTAssertFalse(store.canUndo)
        XCTAssertFalse(store.undo())
    }

    func testFreshCustomizeOrderFollowsProviderDeclarations() {
        let accounts = ProviderKind.allCases.enumerated().map { index, kind in
            Account(kind: kind, label: kind.displayName, addedAt: Date(timeIntervalSince1970: TimeInterval(index)))
        }
        let store = makeStore(registry: CardRegistry(accounts: accounts))

        for account in accounts {
            XCTAssertEqual(
                store.orderedSupportedMetrics(for: account.cardID).map(\.id),
                account.metricDescriptors.map(\.id),
                account.cardID
            )
        }
    }

    private func makeStore(_ defaults: UserDefaults? = nil, registry: CardRegistry = .mock) -> LayoutStore {
        LayoutStore(registry: registry, defaults: defaults ?? isolatedDefaults())
    }
}

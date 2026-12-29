import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class MenuBarStripGateTests: XCTestCase {
    func testChangedStripIsShown() {
        var shown: [MenuBarContent] = []
        var gate = StatusItemController.StripGate()
        gate.show(makeContent(value: "42%"), using: { shown.append($0) })
        gate.show(makeContent(value: "43%"), using: { shown.append($0) })
        gate.show(makeContent(value: "43%"), using: { shown.append($0) })
        XCTAssertEqual(shown, [makeContent(value: "42%"), makeContent(value: "43%")])
    }

    func testAChangedBadgeIsShown() {
        var shown: [MenuBarContent] = []
        var gate = StatusItemController.StripGate()
        let renamed = makeContent(value: "42%", badge: "W")
        gate.show(makeContent(value: "42%", badge: "P"), using: { shown.append($0) })
        gate.show(renamed, using: { shown.append($0) })
        gate.show(renamed, using: { shown.append($0) })
        XCTAssertEqual(shown, [makeContent(value: "42%", badge: "P"), renamed])
    }

    private func makeContent(value: String, badge: String? = nil) -> MenuBarContent {
        MenuBarContent(accounts: [MenuBarContent.Account(
            card: AccountCard(id: "claude", kind: .claude, badge: badge),
            values: [MenuBarContent.Value(id: "claude.session", label: "Session", value: value)]
        )])
    }
}

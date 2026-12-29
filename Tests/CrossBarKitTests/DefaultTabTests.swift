import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class DefaultTabTests: XCTestCase {
    func testColdLaunchAndReopenUseTheDefaultEvenAfterAnotherTabWasSelected() {
        let defaults = isolatedDefaults()
        let popover = PopoverState()

        popover.show(dashboardTab: .sessions)
        popover.show(dashboardTab: .preferred(in: defaults))
        XCTAssertEqual(popover.dashboardTab, .usage)

        defaults.set(DashboardTab.models.rawValue, forKey: DashboardTab.defaultKey)
        popover.dashboardTab = .usage
        popover.show(dashboardTab: .preferred(in: defaults))
        XCTAssertEqual(popover.dashboardTab, .models)
    }

    func testClosingThePanelReturnsSettingsToItsFirstTab() {
        let popover = PopoverState()
        popover.settingsTab = .alerts
        popover.reset()
        XCTAssertEqual(popover.settingsTab, .general)
    }
}

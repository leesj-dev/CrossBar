import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

final class MeasuredPanelHeightsTests: XCTestCase {
    func testEachDashboardTabKeepsItsOwnHeight() {
        var heights = MeasuredPanelHeights()
        heights[.dashboard, .usage] = 700

        XCTAssertNil(heights[.dashboard, .models], "Models would open at Usage's height")

        heights[.dashboard, .models] = 400
        XCTAssertEqual(heights[.dashboard, .usage], 700)
        XCTAssertEqual(heights[.dashboard, .models], 400)
    }

    func testOtherScreensIgnoreTheTab() {
        var heights = MeasuredPanelHeights()
        heights[.settings, .models] = 500

        XCTAssertEqual(heights[.settings, .usage], 500)
    }
}

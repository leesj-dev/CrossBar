import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

final class CodexPlanTests: XCTestCase {
    func testPlanNames() {
        XCTAssertEqual(CodexUsageMapper.formatCodexPlan("team"), "Standard")
        XCTAssertEqual(CodexUsageMapper.formatCodexPlan("self_serve_business_prolite"), "Premium")
        XCTAssertEqual(CodexUsageMapper.formatCodexPlan("plus"), "Plus")
    }
}

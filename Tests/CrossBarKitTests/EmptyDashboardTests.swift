import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class EmptyDashboardTests: XCTestCase {
    func testItInvitesAddingAnAccount() {
        let copy = EmptyDashboardView {}.copy
        XCTAssertEqual(copy.title, "Add an Account")
        XCTAssertEqual(
            copy.message,
            "CrossBar tracks however many accounts you'd like to monitor. Just add them and they'll show right up, even multiple of the same provider!"
        )
    }
}

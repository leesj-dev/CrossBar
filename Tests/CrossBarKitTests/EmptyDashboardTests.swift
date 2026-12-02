import XCTest
@testable import CrossBarKit

@MainActor
final class EmptyDashboardTests: XCTestCase {
    func testOnlyAnInstallThat07RanOnSaysWhyItsAccountsAreGone() {
        let upgraded = isolatedDefaults()
        upgraded.set(1, forKey: "crossbar.settings.schemaVersion")

        let fresh = EmptyDashboardView(defaults: isolatedDefaults()) {}.copy
        XCTAssertEqual(fresh.title, "Add an Account")
        XCTAssertEqual(
            fresh.message,
            "CrossBar tracks however many accounts you'd like to monitor. Just add them and they'll show right up, even multiple of the same provider!"
        )

        let welcome = EmptyDashboardView(defaults: upgraded) {}.copy
        XCTAssertEqual(welcome.title, "Welcome Back")
        XCTAssertEqual(
            welcome.message,
            "CrossBar no longer reads your local accounts automatically. Add back any account you'd like it to track. Even multiple of the same provider!"
        )
    }
}

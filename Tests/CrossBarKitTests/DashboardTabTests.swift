import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

final class DashboardTabTests: XCTestCase {
    func test_preferredFallsBackToUsage() {
        let defaults = UserDefaults(suiteName: #function)!
        defaults.removePersistentDomain(forName: #function)
        XCTAssertEqual(DashboardTab.preferred(in: defaults), .usage)
        defaults.set("priority", forKey: DashboardTab.defaultKey)
        XCTAssertEqual(DashboardTab.preferred(in: defaults), .usage)
        defaults.set("models", forKey: DashboardTab.defaultKey)
        XCTAssertEqual(DashboardTab.preferred(in: defaults), .models)
    }

    func test_lastOpenedUsesRecordedTabAndFallsBackToUsage() {
        let defaults = UserDefaults(suiteName: #function)!
        defaults.removePersistentDomain(forName: #function)
        defaults.set(DashboardTab.DefaultSetting.lastOpened.rawValue, forKey: DashboardTab.defaultKey)
        XCTAssertEqual(DashboardTab.preferred(in: defaults), .usage)
        DashboardTab.recordLastOpened(.sessions, in: defaults)
        XCTAssertEqual(DashboardTab.preferred(in: defaults), .sessions)
        DashboardTab.recordLastOpened(.models, in: defaults)
        XCTAssertEqual(DashboardTab.preferred(in: defaults), .models)
    }

    func test_theAccountsTabCanBeTheDefaultAndTheLastOpened() {
        let defaults = UserDefaults(suiteName: #function)!
        defaults.removePersistentDomain(forName: #function)
        defaults.set(DashboardTab.DefaultSetting.accounts.rawValue, forKey: DashboardTab.defaultKey)
        XCTAssertEqual(DashboardTab.preferred(in: defaults), .accounts)
        defaults.set(DashboardTab.DefaultSetting.lastOpened.rawValue, forKey: DashboardTab.defaultKey)
        DashboardTab.recordLastOpened(.accounts, in: defaults)
        XCTAssertEqual(DashboardTab.preferred(in: defaults), .accounts)
    }
}

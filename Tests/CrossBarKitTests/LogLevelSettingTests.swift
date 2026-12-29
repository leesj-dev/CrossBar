import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

final class LogLevelSettingTests: XCTestCase {
    func testSnapshotWarningsUseTheAppDomain() {
        let defaults = isolatedDefaults()
        let cache = AccountSnapshotCache(userDefaults: defaults)
        var formatted = false
        func message() -> String {
            formatted = true
            return "Synthetic cache warning"
        }
        defaults.set("error", forKey: "logLevel")
        AppLog.warn(.cache, message(), setting: cache.logLevel)
        XCTAssertFalse(formatted)
        defaults.set("debug", forKey: "logLevel")
        AppLog.warn(.cache, message(), setting: cache.logLevel)
        XCTAssertTrue(formatted)
    }

    func testLogLevelReadsTheChoiceSavedByZeroSevenSixteen() {
        let defaults = isolatedDefaults()
        XCTAssertEqual(LogLevelSetting.saved(in: defaults), .info)

        defaults.set("warn", forKey: LogLevelSetting.key)
        XCTAssertEqual(LogLevelSetting.saved(in: defaults), .warn)

        defaults.set("debug", forKey: "logLevel")
        XCTAssertEqual(LogLevelSetting.saved(in: defaults), .debug)
    }

    func testALogLevelKeepsOnlyLinesAtLeastAsSevere() {
        XCTAssertTrue(LogLevelSetting.info.includes(.warn))
        XCTAssertFalse(LogLevelSetting.info.includes(.debug))
        XCTAssertTrue(LogLevelSetting.debug.includes(.debug))
        XCTAssertFalse(LogLevelSetting.error.includes(.warn))
    }
}

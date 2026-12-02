import XCTest
@testable import CrossBarKit

final class LogLevelSettingTests: XCTestCase {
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

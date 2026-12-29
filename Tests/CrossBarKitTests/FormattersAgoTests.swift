import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

final class FormattersAgoTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func ago(_ seconds: TimeInterval) -> String {
        Formatters.ago(now.addingTimeInterval(-seconds), now: now)
    }

    func test_underAMinuteIsJustNow() {
        XCTAssertEqual(ago(0), "just now")
        XCTAssertEqual(ago(59), "just now")
    }

    func test_minutesHoursAndDays() {
        XCTAssertEqual(ago(60), "1m ago")
        XCTAssertEqual(ago(59 * 60 + 59), "59m ago")
        XCTAssertEqual(ago(3600), "1h ago")
        XCTAssertEqual(ago(23 * 3600 + 3599), "23h ago")
        XCTAssertEqual(ago(86_400), "1d ago")
        XCTAssertEqual(ago(3 * 86_400 + 5), "3d ago")
        XCTAssertEqual(ago(7 * 86_400 - 1), "6d ago")
    }

    func test_aWeekOrMoreIsADate() {
        let date = now.addingTimeInterval(-7 * 86_400)
        XCTAssertEqual(Formatters.ago(date, now: now), Formatters.monthDayLabel(date))
    }

    func test_aFutureDateIsJustNow() {
        XCTAssertEqual(Formatters.ago(now.addingTimeInterval(3600), now: now), "just now")
    }
}

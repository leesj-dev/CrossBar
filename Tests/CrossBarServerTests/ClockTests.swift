import Foundation
import XCTest
@testable import CrossBarServer

final class ClockTests: XCTestCase {
    private func zone(_ name: String) throws -> TimeZone { try XCTUnwrap(Clock.zone(name)) }

    func testMidnightFollowsTheZone() throws {
        XCTAssertEqual(Clock.midnight(t("2026-12-10T16:30Z"), zone: try zone("Asia/Seoul")), t("2026-12-10T15:00Z"))
        // Midnight is skipped in Santiago on this day.
        XCTAssertEqual(Clock.midnight(t("2026-09-06T12:00Z"), zone: try zone("America/Santiago")), t("2026-09-06T04:00Z"))
        // It comes twice in Havana on this day.
        XCTAssertEqual(Clock.midnight(t("2026-11-01T12:00Z"), zone: try zone("America/Havana")), t("2026-11-01T04:00Z"))
    }

    func testADayThatWasSkippedStartsAfterTheGap() throws {
        // Samoa went from 29 to 31 December 2011.
        let apia = try zone("Pacific/Apia")
        let day = Clock.day(t("2011-12-29T12:00Z"), zone: apia)
        XCTAssertEqual(Clock.local(day: day, adding: 1, hour: 0, zone: apia), t("2011-12-30T10:00Z"))
    }

    func testTimesAreWrittenWithANumericOffsetOrZ() throws {
        XCTAssertEqual(Clock.localText(t("2026-12-22T10:00Z"), zone: try zone("Asia/Seoul")), "2026-12-22T19:00:00+09:00")
        XCTAssertEqual(Clock.localText(t("2026-12-22T10:00Z"), zone: try zone("UTC")), "2026-12-22T10:00:00+00:00")
        XCTAssertEqual(Clock.utcText(t("2026-12-22T10:00Z")), "2026-12-22T10:00:00Z")
        XCTAssertEqual(Clock.utcText(Clock.endOfTime), "+10000-01-01T00:00:00Z")
        XCTAssertEqual(Clock.utcText(Int.max), "1970-01-01T00:00:00Z")
    }

    func testTimesAreCutToSeconds() {
        XCTAssertEqual(Clock.parse("2026-12-27T07:00:00.999Z"), t("2026-12-27T07:00Z"))
        XCTAssertNil(Clock.parse("tomorrow"))
        XCTAssertNil(Clock.parse("-0001-01-01T00:00:00Z"))
    }

    func testEveryFormOfATimeIsRead() {
        let time = t("2026-12-27T07:00Z")
        for text in [
            "2026-12-27t07:00:00z", "2026-12-27 07:00:00Z", "2026-12-27T16:00:00+09:00", "2026-12-27T01:30:00-05:30",
            "2026-12-27T01:30:00\u{2212}05:30", "2026-12-27T07:00:00.1234567890123Z", "2026-12-27T06:59:60+00:00",
        ] {
            XCTAssertEqual(Clock.parse(text), text.contains(":60") ? time - 1 : time, text)
        }
        for text in [
            "", "2026-12-27", "2026-12-27T07:00Z", "2026-12-27T07:00:00", "2026-12-27T07:00:00.Z", "2026-12-27T07:00:00+0900",
            "2026-12-27T07:00:00+09", "2026-12-27T07:00:00+24:00", "2026-12-27T07:00:00+09:60", "2026-02-29T07:00:00Z",
            "2026-13-01T07:00:00Z", "2026-12-27T24:00:00Z", "2026-12-27T07:00:61Z", "2026-12-27_07:00:00Z",
            "2026-12-27T07:00:00Z ", "1969-12-31T23:59:59Z", "9999-12-31T23:59:59-00:01", "２026-12-27T07:00:00Z",
        ] {
            XCTAssertNil(Clock.parse(text), text)
        }
        XCTAssertEqual(Clock.parse("9999-12-31T23:59:59Z"), Clock.endOfTime - 1)
        XCTAssertEqual(Clock.parse("1970-01-01T00:00:00Z"), 0)
    }

    func testOnlyNamesOfTheDatabaseAreZones() {
        for name in ["Asia/Seoul", "Asia/Calcutta", "Asia/Kolkata", "UTC", "Etc/GMT+9", "America/Argentina/Ushuaia"] {
            XCTAssertNotNil(Clock.zone(name), name)
        }
        for name in ["", "GMT+9", "KST", "asia/seoul", "Asia/Nowhere", "/etc/localtime", "../Asia/Seoul", "Asia/Seoul "] {
            XCTAssertNil(Clock.zone(name), name)
        }
    }

    func testHoursStartWhereTheClockDoes() throws {
        XCTAssertEqual(Clock.hour(t("2026-12-22T09:50Z"), zone: try zone("Asia/Kolkata")), t("2026-12-22T09:30Z"))
    }

    func testDaysAreCountedFrom1970() {
        XCTAssertEqual([0, 86_399, 86_400, -1].map(Clock.utcDay), [0, 0, 1, -1])
        XCTAssertLessThan(Clock.utcDay(Int.min), Clock.utcDay(Int.max))
    }
}

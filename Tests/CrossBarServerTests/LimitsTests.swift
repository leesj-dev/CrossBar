import CrossBarLinkLines
import CrossBarMessages
import Foundation
import XCTest
@testable import CrossBarServer

private let week = 604_800

private func reading(_ time: Int, _ used: Double, _ resetsAt: Int?, _ window: Int) -> Sample {
    Sample(fetchedAt: time, used: used, limit: 100, resetsAt: resetsAt, windowSeconds: window)
}

private func filled(_ samples: [Sample]) throws -> Database {
    let database = try Database.inMemory()
    for sample in samples {
        try database.store(account: "codex:a", resource: "weekly", mac: "m", sample, onConflict: .update)
    }
    return database
}

/// Readings as (time, percent, reset time or "").
private func chart(_ readings: [(String, Double, String)], _ window: Int, _ now: String, _ zone: String) throws -> LimitHistory {
    let samples = readings.map { at, used, resetsAt in reading(t(at), used, resetsAt.isEmpty ? nil : t(resetsAt), window) }
    return try filled(samples).history(account: "codex:a", resource: "weekly", now: t(now), zone: try XCTUnwrap(Clock.zone(zone)))
}

private func readSlots(_ history: LimitHistory) -> [String] {
    history.slots.compactMap { slot in slot.percent.map { "\(slot.start) \($0)" } }
}

/// Start, percent and whether it is the current one.
private func windows(_ history: LimitHistory) -> [String] {
    history.windows.map { "\($0.start ?? "-") \($0.percent) \($0.current)" }
}

final class LimitsTests: XCTestCase {
    func testTodaysUse() throws {
        let seoul = try XCTUnwrap(Clock.zone("Asia/Seoul"))
        let midnight = t("2026-12-21T15:00Z")
        let r1: Int? = midnight + 3 * 86_400
        let r2 = r1.map { $0 + week }
        let near = r1.map { $0 + 2 }
        let cases: [([(Double, Double, Int?)], Int?)] = [
            ([(-5, 10, r1), (-1, 20, r1), (9, 25, r1), (18, 31, r1)], 11),
            ([(0, 20, r1), (12, 24, r1)], 4),
            ([(8, 40, r1), (12, 43, r1), (20, 50, r1)], 10),
            ([(8, 40, r1)], nil),
            ([(-3, 40, r1), (-1, 41, r1)], nil),
            ([(-1, 80, r1), (6, 90, r1), (10, 100, r1), (14, 4, r2), (20, 9, r2)], 9),
            ([(-1, 98, r1), (1, 99, r1), (3, 0, r2), (19, 7, r2)], 7),
            ([(-1, 0, r1), (8, 7, r1), (9, 6, r1), (10, 7, r1)], 7),
            ([(-1, 60, nil), (8, 70, nil), (16, 2, nil)], 2),
            ([(-1, 50, r1), (8, 53, near)], 3),
            ([(8, 47.21, r1), (12, 62.35, r1), (12 + 5.0 / 60, 61.74, r1)], 15),
            ([(-30, 10, r1), (9, 25, r1), (18, 31, r1)], 6),
            ([(-30, 10, r1), (9, 25, r1)], nil),
            ([(-12, 10, r1), (9, 25, r1)], 15),
            ([], nil)
        ]
        for (index, (readings, expected)) in cases.enumerated() {
            let samples = readings.map { hours, used, resetsAt in
                reading(midnight + Int((hours * 3600).rounded()), used, resetsAt, week)
            }
            let found = try filled(samples).todayDelta(account: "codex:a", resource: "weekly", now: midnight + 23 * 3600, zone: seoul)
            XCTAssertEqual(found, expected, "case \(index)")
        }
        let of200 = [-1, 8].map { hour in
            var sample = reading(midnight + hour * 3600, hour < 0 ? 20 : 40, r1, week)
            sample.limit = 200
            return sample
        }
        XCTAssertEqual(Limits.delta(of200, midnight: midnight), 10)
    }

    func testAWeeklyLimitShowsHalfDays() throws {
        let resets = "2026-12-25T00:00Z"
        let seoul = try chart(
            [("2026-12-20T16:00Z", 10, resets), ("2026-12-21T02:59Z", 14, resets), ("2026-12-21T03:00Z", 15, resets)],
            week, "2026-12-22T01:00Z", "Asia/Seoul")
        XCTAssertEqual(seoul.windowSeconds, week)
        XCTAssertEqual(seoul.slots.count, 55)
        XCTAssertEqual(seoul.slots[0].start, "2026-11-25T00:00:00+09:00")
        XCTAssertNil(seoul.slots[54].percent)
        XCTAssertEqual(readSlots(seoul), ["2026-12-21T00:00:00+09:00 14.0", "2026-12-21T12:00:00+09:00 15.0"])
        XCTAssertEqual(windows(seoul), ["2026-12-18T09:00:00+09:00 15.0 true"])
        XCTAssertEqual(seoul.windows[0].readAt, "2026-12-21T12:00:00+09:00")
        XCTAssertEqual(seoul.windows[0].resetsAt, "2026-12-25T09:00:00+09:00")

        let newYork = try chart([("2026-11-02T00:00Z", 1, "")], week, "2026-11-02T17:00Z", "America/New_York")
        XCTAssertEqual(newYork.slots.count, 56)
        XCTAssertEqual(newYork.slots[0].start, "2026-10-06T00:00:00-04:00")
        XCTAssertTrue(newYork.slots.contains {
            $0.start == "2026-11-01T00:00:00-04:00" && $0.end == "2026-11-01T12:00:00-05:00"
        })
    }

    func testAShortLimitShowsHours() throws {
        let utc = try chart(
            [("2026-12-22T08:10Z", 30, "2026-12-22T09:00Z"), ("2026-12-22T09:20Z", 5, "2026-12-22T14:00Z")],
            18_000, "2026-12-22T09:30Z", "UTC")
        XCTAssertEqual(utc.slots.count, 48)
        XCTAssertEqual(readSlots(utc), ["2026-12-22T08:00:00+00:00 30.0", "2026-12-22T09:00:00+00:00 5.0"])
        XCTAssertEqual(windows(utc), ["2026-12-22T04:00:00+00:00 30.0 false", "2026-12-22T09:00:00+00:00 5.0 true"])

        let newYork = try chart([("2026-11-01T06:00Z", 1, "")], 18_000, "2026-11-01T06:30Z", "America/New_York")
        XCTAssertEqual(newYork.slots[0].start, "2026-10-30T03:00:00-04:00")
        XCTAssertEqual(newYork.slots[46].start, "2026-11-01T01:00:00-04:00")
        XCTAssertEqual(newYork.slots[47].start, "2026-11-01T01:00:00-05:00")

        let kolkata = try chart([("2026-12-22T09:00Z", 1, "")], 18_000, "2026-12-22T09:50Z", "Asia/Kolkata")
        XCTAssertEqual(kolkata.slots[47].start, "2026-12-22T15:00:00+05:30")
    }

    func testWindowsSplitWhereTheLimitStartedOver() throws {
        func at(_ readings: [(String, Double, String)]) throws -> LimitHistory {
            func day(_ time: String) -> String { time.isEmpty ? "" : "2026-12-22T\(time)Z" }
            return try chart(readings.map { (day($0.0), $0.1, day($0.2)) }, 18_000, "2026-12-22T08:00Z", "UTC")
        }
        func starts(_ history: LimitHistory) -> [String] {
            history.windows.map { window in
                "\(window.start.map { String($0.dropFirst(11).prefix(5)) } ?? "-") \(window.percent)"
            }
        }
        let idle = try at([("05:00", 0, "10:00"), ("06:00", 0, "11:00"), ("07:00", 3, "11:30")])
        XCTAssertEqual(starts(idle), ["06:30 3.0"])
        let reset = try at([("05:00", 90, "08:00"), ("06:10", 2, "11:00")])
        XCTAssertEqual(starts(reset), ["03:00 90.0", "06:00 2.0"])
        let early = try at([("05:00", 90, "05:01"), ("05:10", 2, "09:58")])
        XCTAssertEqual(starts(early), ["00:01 90.0", "05:00 2.0"])
        let unknown = try at([("05:00", 60, ""), ("06:00", 4, "")])
        XCTAssertEqual(starts(unknown), ["- 60.0", "05:00 4.0"])
        let unscheduled = try at([("05:00", 90, "08:00"), ("05:10", 1, "08:00"), ("06:00", 9, "08:00")])
        XCTAssertEqual(starts(unscheduled), ["03:00 90.0", "05:00 9.0"])
        let corrected = try at([("05:00", 62.35, "08:00"), ("05:10", 55, "08:00"), ("06:20", 3, "11:00"), ("06:30", 1, "11:00")])
        XCTAssertEqual(starts(corrected), ["03:00 55.0", "06:00 1.0"])
        XCTAssertTrue(unknown.windows[1].current, "without a reset time the last one is current")
    }

    func testAChangeOfPlanIsNoReset() {
        func on(_ plan: String, _ used: Double) -> Sample {
            var sample = reading(0, used, week, week)
            sample.plan = plan
            return sample
        }
        XCTAssertTrue(Limits.wasReset(on("Pro", 50), on("Pro", 10)))
        XCTAssertFalse(Limits.wasReset(on("Pro", 50), on("Max 5x", 10)))
    }

    func testALimitWithoutReadingsHasNoHistory() throws {
        let empty = try Database.inMemory().history(
            account: "codex:a", resource: "weekly", now: t("2026-12-22T01:00Z"), zone: try XCTUnwrap(Clock.zone("UTC")))
        XCTAssertEqual(json(empty), json(#"{"window_seconds":0,"usage":"unsupported","slots":[],"windows":[]}"#))
        let later = try chart([("2026-12-23T00:00Z", 1, "")], week, "2026-12-22T01:00Z", "UTC")
        XCTAssertTrue(later.slots.isEmpty, "readings after now are ignored")
    }

    func testFieldsThatAreNotKnownAreLeftOut() throws {
        let history = LimitHistory(
            windowSeconds: 1, slots: [.init(start: "a", end: "b")],
            windows: [.init(readAt: "c", percent: .infinity, current: true)])
        XCTAssertEqual(
            json(history),
            json(#"{"window_seconds":1,"usage":"unsupported","slots":[{"start":"a","end":"b"}],"#
                + #""windows":[{"read_at":"c","percent":null,"current":true}]}"#))
    }

    private func accounts(_ message: String) throws -> [LinkAccount] {
        guard case .limits(let accounts)? = try LinkMessage.parse(Data(message.utf8)) else {
            XCTFail("not limits")
            return []
        }
        return accounts
    }

    func testReadingsOfAMessageAreStored() throws {
        var accounts = try accounts(TestServer.limits)
        let database = try Database.inMemory()
        func stored(_ resource: String) throws -> [Sample] {
            try database.samples(account: "claude:0123456789abcdef", resource: resource, from: 0, to: Int.max)
        }
        try database.record(accounts, mac: "m")
        XCTAssertEqual(
            try stored("weekly"),
            [Sample(
                fetchedAt: 1_798_340_400, used: 31, limit: 100, resetsAt: t("2026-12-30T00:00Z"), windowSeconds: week, plan: "Max")])
        let series = try database.connection.first("SELECT count(*) FROM series") { try $0.int(0) }
        XCTAssertEqual(series, 2, "a balance is not stored")

        accounts[0].plan = "Ultra"
        try database.record(accounts, mac: "m")
        XCTAssertEqual(try stored("weekly").count, 1)
        XCTAssertEqual(try stored("weekly").first?.plan, "Ultra")
    }

    /// A number that is a text and a resource that is no object can't be in a `LimitResource`, so they aren't here.
    func testOddResourcesAreSkipped() throws {
        func resource(_ kind: String, _ used: Double?, _ limit: Double?) -> LimitResource {
            var resource = LimitResource(kind: kind, unit: "percent")
            resource.used = used
            resource.limit = limit
            return resource
        }
        var e = resource("consumption", 1, 50)
        e.resetsAt = "soon"
        e.windowSeconds = -1
        let account = LinkAccount(
            key: AccountKey(rawValue: "claude:a"), provider: "claude", providerName: "Claude", name: "A", fetchedAt: 1_798_340_400,
            resources: [
                "a": resource("consumption", 1, nil), "b": resource("consumption", 1, 0), "e": e,
                "f": resource("balance", 1, 100), "g": resource("consumption", .nan, 100)
            ])
        let database = try Database.inMemory()
        try database.record([account], mac: "m")
        for name in ["a", "b", "f", "g"] {
            XCTAssertTrue(try database.samples(account: "claude:a", resource: name, from: 0, to: Int.max).isEmpty, name)
        }
        let kept = try XCTUnwrap(database.samples(account: "claude:a", resource: "e", from: 0, to: Int.max).first)
        XCTAssertEqual(kept.percent, 2)
        XCTAssertNil(kept.resetsAt)
        XCTAssertNil(kept.windowSeconds)
    }

    func testTimesAtTheEndsOfNumbersEndNothing() throws {
        let utc = try XCTUnwrap(Clock.zone("UTC"))
        let database = try filled([
            reading(Int.min, 1, Int.min, Int.max), reading(0, 2, Int.max, Int.max), reading(Int.max, 3, Int.min, Int.max)
        ])
        for now in [Int.min, 0, Int.max] {
            _ = try database.history(account: "codex:a", resource: "weekly", now: now, zone: utc)
            _ = try database.todayDelta(account: "codex:a", resource: "weekly", now: now, zone: utc)
        }
    }
}

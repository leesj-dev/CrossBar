import CrossBarMessages
import Foundation
import XCTest
@testable import CrossBarServer

private func reading(_ time: Int, _ used: Double, _ resetsAt: Int) -> Sample {
    Sample(fetchedAt: time, used: used, limit: 100, resetsAt: resetsAt)
}

/// A time on 2026-12-22, UTC.
private func at(_ clock: String) -> Int { t("2026-12-22T\(clock)Z") }

/// An account's weight and its readings, each (clock, percent, reset hour).
private typealias Weighted = (Double, [(String, Double, String)])

private var holiday: BurnRate.Promotion {
    BurnRate.Promotion(provider: "claude", start: at("19:00"), end: t("2026-12-30T00:00Z"), factor: 2)
}

/// Runs of bins from a time on, each (count, points, dollars).
private func bins(_ from: String, _ runs: [(Int, Double, Double)]) -> [BurnRate.Bin] {
    runs.flatMap { count, points, dollars in Array(repeating: (points, dollars), count: count) }
        .enumerated()
        .map { index, bin in
            BurnRate.Bin(start: at(from) + index * BurnRate.step, points: bin.0, dollars: bin.1, recorded: true)
        }
}

final class BurnRateTests: XCTestCase {
    private var utc: TimeZone { Clock.zone("UTC")! }

    private func close(_ found: Double, _ expected: Double, line: UInt = #line) {
        XCTAssertEqual(found, expected, accuracy: 1e-6, line: line)
    }

    private func hourly(_ accounts: [Weighted]) -> [(Int, Double)] {
        let groups = accounts.map { weight, readings in
            BurnRate.Group(samples: readings.map { reading(at($0.0), $0.1, at($0.2)) }, weight: weight)
        }
        return BurnRate.points(groups, length: BurnRate.hour) { Clock.hour($0, zone: utc) }
            .sorted { $0.key < $1.key }
            .map { ($0.key, $0.value) }
    }

    func testPointsPerHour() {
        let r = "14:00"
        func expect(_ accounts: [Weighted], _ hour: String, _ points: Double, line: UInt = #line) {
            let found = hourly(accounts)
            XCTAssertEqual(found.count, 1, "\(found)", line: line)
            XCTAssertEqual(found.first?.0, at(hour), line: line)
            XCTAssertEqual(found.first?.1 ?? .nan, points, accuracy: 1e-9, line: line)
        }
        var a = [("09:50", 10.0, r), ("10:10", 14, r), ("10:30", 20, r), ("10:50", 20, r), ("11:00", 20, r)]
        var b = [("09:50", 50.0, r), ("10:10", 53, r), ("10:35", 53, r), ("11:00", 53, r)]
        expect([(1, a), (1, b)], "10:00", 9.5)
        a = [("10:00", 10, r), ("10:30", 12, r), ("11:00", 12, r)]
        b = [("10:00", 20, r), ("10:30", 23, r), ("11:00", 23, r)]
        expect([(1, a), (5, b)], "10:00", 17)
        expect([(1, [("10:00", 10, r), ("10:30", 10, r), ("11:00", 17, r)])], "10:00", 7)
        let reset = [("13:50", 90.0, r), ("14:10", 4, "19:00"), ("14:35", 8, "19:00"), ("15:00", 8, "19:00")]
        expect([(1, reset)], "14:00", 6)
        expect([(1, [("10:00", 30, r), ("10:30", 29, r), ("11:00", 29, r)])], "10:00", 0)
        let gap = [
            ("08:50", 1.0, r), ("09:10", 2, r), ("11:10", 60, r), ("11:40", 61, r), ("12:10", 64, r), ("12:35", 65, r),
            ("13:00", 65, r),
        ]
        expect([(1, gap)], "12:00", 2)
    }

    func testWeights() {
        typealias Splits = [(plan: String, split: BurnRate.Split)]
        func ramp(_ step: Double) -> [Sample] {
            (0..<13).map { reading(at("09:00") + $0 * 600, Double($0) * step, t("2026-12-30T00:00Z")) }
        }
        func both(_ plan: String) -> (plan: String, split: BurnRate.Split) { (plan, .init(session: ramp(8), weekly: ramp(1))) }
        func weekly(_ plan: String) -> (plan: String, split: BurnRate.Split) { (plan, .init(weekly: ramp(1))) }
        func check(_ provider: String, _ splits: Splits, _ weights: [Double]?, coarse: Bool = false, line: UInt = #line) {
            let found = BurnRate.groups(provider: provider, splits: splits)
            XCTAssertEqual(found?.groups.map(\.weight), weights, line: line)
            if weights != nil { XCTAssertEqual(found?.coarse, coarse, line: line) }
        }
        check("claude", [both("Enterprise"), both("Enterprise")], [1, 1])
        check("claude", [both("Pro"), both("Max"), both("Team"), both("Team 5x")], [1, 5, 1.25, 6.25])
        check("codex", [both("Plus"), both("Team"), both("Standard")], [1, 1, 1])
        check("claude", [both("Pro"), weekly("Ultra")], [1, 80], coarse: true)
        check("codex", [weekly("Pro 100"), weekly("Pro 500")], [10, 50], coarse: true)
        check("codex", [weekly("New Plan")], [1], coarse: true)
        check("codex", [both("Plus"), both("Enterprise")], nil)
        check("codex", [], nil)
        let little = (plan: "Pro", split: BurnRate.Split(session: ramp(8), weekly: ramp(0.5)))
        check("claude", [little, weekly("Ultra")], nil)
    }

    func testTheTypicalCostIsTheMedianDay() throws {
        let seoul = try XCTUnwrap(Clock.zone("Asia/Seoul"))
        var hours: [Int: Double] = [:]
        var costs: [Int: Double] = [:]
        func add(_ entries: [(String, Double, Double?)]) -> Double? {
            for (time, points, dollars) in entries {
                let hour = t("2026-12-\(time):00Z")
                hours[hour] = points
                if let dollars { costs[hour] = dollars }
            }
            return BurnRate.typicalCost(hours: hours, costs: costs, promotions: [holiday], zone: seoul)
        }
        let twoDays = add([
            ("17T09", 9, 90), ("18T09", 20, 8), ("18T10", 0, 2), ("18T11", 15, nil), ("19T09", 12, 1), ("19T10", 40, nil),
            ("20T14", 10, 6),
        ])
        XCTAssertNil(twoDays)
        let more = add([("20T15", 10, 9), ("22T18", 10, 7), ("22T19", 50, 100), ("24T09", 50, 100)])
        close(try XCTUnwrap(more), 0.65)
    }

    func testCurves() {
        func draw(_ bins: [BurnRate.Bin]) -> [(time: Int, percent: Double)] {
            BurnRate.curve(bins, promotions: [holiday], typical: 0.4, smoothing: BurnRate.smoothing)
        }

        let steady = draw(bins("09:00", [(6, 2, 0.8), (6, 8, 3.2)]))
        XCTAssertEqual(steady.count, 12)
        XCTAssertEqual(steady[0].time, at("09:05"))
        for point in steady { close(point.percent, 100) }

        let slope = draw(bins("07:00", [(24, 4, 1.6), (24, 4, 3.2)]))
        XCTAssertEqual(slope.count, 48)
        XCTAssertLessThan(abs(slope[0].percent - 100), 1)
        XCTAssertLessThan(abs(slope[47].percent - 200), 1)
        XCTAssertTrue(zip(slope, slope.dropFirst()).allSatisfy { $1.percent >= $0.percent - 1e-9 })
        close(slope[23].percent, 146.668743)
        close(slope[24].percent, 153.331257)

        let promotion = draw(bins("18:00", [(6, 4, 1.6), (6, 4, 3.2)]))
        XCTAssertEqual(promotion.count, 12)
        for (index, point) in promotion.enumerated() { close(point.percent, index < 6 ? 100 : 200) }

        let ends = draw(bins("09:00", [(6, 10, 4), (12, 0, 0)]))
        XCTAssertEqual(ends.count, 12)
        XCTAssertEqual(ends[11].time, at("10:55"))

        XCTAssertTrue(draw(bins("09:00", [(6, 0.5, 0.2)])).isEmpty)

        var elsewhere = bins("09:00", [(14, 4, 0.01), (24, 4, 1.6)])
        BurnRate.markRecorded(&elsewhere, typical: 0.4, near: BurnRate.step)
        XCTAssertTrue(!elsewhere[12].recorded && elsewhere[13].recorded, "its message may be in the next bin")
        let drawn = draw(elsewhere)
        XCTAssertEqual(drawn.count, 25)
        XCTAssertEqual(drawn[0].time, at("11:15"))
        close(drawn[0].percent, 87.585381)
        XCTAssertLessThan(abs(drawn[24].percent - 100), 1)

        var quarter = bins("09:00", [(12, 4, 0.4)])
        BurnRate.markRecorded(&quarter, typical: 0.4, near: BurnRate.step)
        let low = draw(quarter)
        XCTAssertEqual(low.count, 12)
        for point in low { close(point.percent, 25) }
    }

    /// Two accounts with the same readings each day from the 18th on, and that day's cost.
    private func endToEnd(_ plans: [String?], _ current: [String: String], _ dollars: [Double]) throws -> [BurnRate] {
        let database = try Database.inMemory()
        var costs: [LinkCost] = []
        for (index, dollars) in dollars.enumerated() {
            func time(_ clock: String) -> Int { t("2026-12-\(18 + index)T\(clock)Z") }
            for (account, plan) in zip(["claude:a", "claude:b"], plans) {
                for (clock, used) in [("09:50", 0.0), ("10:10", 4), ("10:35", 10), ("11:00", 10)] {
                    var sample = reading(time(clock), used, time("15:00"))
                    sample.plan = plan
                    try database.store(account: account, resource: "session", mac: "m", sample, onConflict: .update)
                }
            }
            costs.append(LinkCost(start: time("10:20"), dollars: dollars))
            costs.append(LinkCost(start: time("10:50"), dollars: 0.0001))
        }
        return try database.burnRates(costs: ["claude": costs, "codex": costs], plans: current, now: at("12:00"), zone: utc)
    }

    func testAProvidersAccountsAreAddedUp() throws {
        let dollars: [Double] = [8, 10, 6, 7, 16]
        let current = ["claude:a": "Pro", "claude:b": "Max"]
        let cases: [([String?], [String: String])] = [(["Pro", "Pro"], [:]), (["Pro", "Max"], [:]), ([nil, nil], current)]
        for (plans, current) in cases {
            let rates = try endToEnd(plans, current, dollars)
            XCTAssertEqual(rates.count, 1, "codex has cost but no readings")
            let rate = try XCTUnwrap(rates.first)
            XCTAssertEqual(rate.providerKind, "claude")
            XCTAssertEqual(rate.from, "2026-12-19T13:00:00+00:00")
            XCTAssertEqual(rate.to, "2026-12-22T13:00:00+00:00")
            XCTAssertEqual(
                rate.promotions, [.init(start: "2026-12-21T19:00:00+00:00", end: "2027-01-04T00:00:00+00:00", factor: 2)])
            let expected: [(String, [Double])] = [
                ("20", [105.585704, 106.283828, 106.941291, 107.556925, 108.129626, 108.658353, 109.142140]),
                ("21", [123.183120, 123.997579, 124.764598, 125.482816, 126.150942, 126.767764, 127.332153]),
                ("22", [281.558653, 283.420013, 285.172917, 286.814249, 288.341059, 289.750573]),
            ]
            XCTAssertEqual(rate.points.count, expected.reduce(0) { $0 + $1.1.count })
            var points = rate.points.makeIterator()
            for (day, percents) in expected {
                let first = t("2026-12-\(day)T09:55Z")
                for (index, percent) in percents.enumerated() {
                    let point = try XCTUnwrap(points.next())
                    XCTAssertEqual(point.time, Clock.localText(first + index * BurnRate.step, zone: utc))
                    close(point.percent, percent)
                }
            }
        }
    }

    func testGeminiAndTheModelsOfOthersAreMeasuredApartInAntigravity() throws {
        /// The rates of five days with 16 measured points a day of each limit that is named, and these costs.
        func rates(_ resources: [String], _ dollars: [String: [Double]]) throws -> [BurnRate] {
            let database = try Database.inMemory()
            func time(_ day: Int, _ clock: String) -> Int { t("2026-12-\(18 + day)T\(clock)Z") }
            for day in 0..<5 {
                for (clock, used) in [("09:50", 0.0), ("10:10", 8), ("10:35", 20), ("11:00", 20)] {
                    for resource in resources {
                        let sample = reading(time(day, clock), used, time(day, "15:00"))
                        try database.store(account: "antigravity:a", resource: resource, mac: "m", sample, onConflict: .update)
                    }
                }
            }
            let costs = dollars.mapValues { days in
                days.enumerated().flatMap { day, dollars in
                    [LinkCost(start: time(day, "10:20"), dollars: dollars), LinkCost(start: time(day, "10:50"), dollars: 0.0001)]
                }
            }
            return try database.burnRates(costs: costs, plans: [:], now: at("12:00"), zone: utc)
        }
        let gemini = ["geminiSession", "geminiWeekly"], other = ["nonGeminiSession", "nonGeminiWeekly"]
        let steady = [4.0, 4, 4, 4, 4], doubled = [4.0, 4, 4, 4, 8]

        let both = try rates(gemini + other, ["antigravity": steady, "antigravityOther": doubled])
        XCTAssertEqual(both.map(\.providerKind), ["antigravity", "antigravity"])
        XCTAssertEqual(both.map(\.models), ["gemini", "other"])
        guard both.count == 2 else { return }
        let (geminiNow, otherNow) = (try XCTUnwrap(both[0].points.last).percent, try XCTUnwrap(both[1].points.last).percent)
        XCTAssertEqual(otherNow, 2 * geminiNow, accuracy: 0.01, "each goes by its own cost")

        XCTAssertEqual(try rates(gemini + other, ["antigravityOther": steady]).map(\.models), ["other"])
        XCTAssertEqual(try rates(gemini, ["antigravity": steady, "antigravityOther": steady]).map(\.models), ["gemini"])
        XCTAssertTrue(try rates(other, ["antigravity": steady]).isEmpty, "Gemini's cost says nothing about the other limit")
    }

    func testAProviderIsLeftOutWithoutEnoughToTell() throws {
        XCTAssertTrue(try endToEnd(["Pro", "Pro"], [:], [8, 10]).isEmpty)
        XCTAssertTrue(try endToEnd(["Pro", "Enterprise"], [:], [8, 10, 6, 7, 16]).isEmpty)
        XCTAssertTrue(try Database.inMemory().burnRates(costs: [:], plans: [:], now: at("12:00"), zone: utc).isEmpty)
    }

    func testTheHolidayPromotion() {
        XCTAssertEqual(BurnRate.announced[0].start, t("2026-12-21T19:00Z"))
        XCTAssertEqual(BurnRate.announced[0].end, t("2027-01-04T00:00Z"))
    }

    func testARateLooksAsAgreed() {
        let rate = BurnRate(
            providerKind: "claude", from: "a", to: "b", points: [.init(time: "c", percent: 100)],
            promotions: [.init(start: "d", end: "e", factor: 2)])
        XCTAssertEqual(
            json(rate),
            json(#"{"provider_kind":"claude","from":"a","to":"b","points":[{"time":"c","percent":100}],"#
                + #""promotions":[{"start":"d","end":"e","factor":2}]}"#))
        XCTAssertEqual(
            json(BurnRate(providerKind: "antigravity", models: "other", from: "a", to: "b", points: [], promotions: [])),
            json(#"{"provider_kind":"antigravity","models":"other","from":"a","to":"b","points":[],"promotions":[]}"#))
    }

    func testCostsAtTheEndsOfNumbersEndNothing() throws {
        let database = try Database.inMemory()
        for (index, time) in [0, 600, at("11:00")].enumerated() {
            try database.store(
                account: "claude:a", resource: "session", mac: "m", reading(time, Double(index), 0), onConflict: .update)
        }
        let costs = [LinkCost(start: Int.min, dollars: .infinity), LinkCost(start: Int.max, dollars: -1)]
        for now in [Int.min, 0, at("12:00"), Int.max] {
            _ = try database.burnRates(costs: ["claude": costs], plans: [:], now: now, zone: utc)
        }
    }
}

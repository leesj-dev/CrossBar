import XCTest
@testable import CrossBarUsage

final class UsagePartTests: XCTestCase {
    private let utc = "UTC"
    /// 2026-12-27T15:00:00Z, the first hour of 28 December in Seoul.
    private let hour = 1_798_383_600

    private func part(
        _ start: Int, _ session: String, tokens: Int, requests: Int = 1, cost: Double? = 1, model: String = "m"
    ) -> UsagePart {
        var part = UsagePart(start: start, harness: .claude, model: model, session: session)
        part.amount.requests = requests
        part.amount.tokens = TokenCounts(input: tokens)
        part.amount.cost = cost ?? 0
        part.amount.pricedRequests = cost == nil ? 0 : requests
        part.amount.pricedTokens = cost == nil ? 0 : tokens
        return part
    }

    /// What a Mac reports that used these.
    private func report(_ parts: [UsagePart], zone: String = "UTC") -> UsageReport {
        UsageReport(rows: [], events: [], skipped: 0, timeZone: zone, updatedAt: .distantPast)
            .adding([UsagePart.byDay(parts)], ownParts: [:])
    }

    /// The report of a Mac that used `own`, with what the others tell added.
    private func joined(_ own: [UsagePart], with macs: [[UsagePart]], zone: String = "UTC") -> UsageReport {
        report(own, zone: zone).adding(macs.map(UsagePart.byDay), ownParts: UsagePart.byDay(own))
    }

    func test_theUsageOfOtherMacsIsAddedToTheHoursOfThisTimeZone() {
        let own = [part(hour - 900, "claude:a", tokens: 10), part(hour, "claude:a", tokens: 20)]
        let all = joined(own, with: [
            [part(hour + 900, "claude:b", tokens: 5, cost: nil), part(hour + 1_800, "claude:b", tokens: 7, model: "n")],
            [part(hour + 2_700, "claude:c", tokens: 1)]
        ], zone: "Asia/Seoul")
        XCTAssertEqual(all.rows.map(\.date.rawValue), ["2026-12-27", "2026-12-28", "2026-12-28"])
        XCTAssertEqual(all.rows.map(\.model), ["m", "m", "n"])
        XCTAssertEqual(all.rows.map(\.tokens.total), [10, 26, 7])
        XCTAssertEqual(all.rows.map(\.cost), [1, 2, 1])
        XCTAssertEqual(all.rows.map(\.unpricedRequests), [0, 1, 0])
        XCTAssertEqual(all.rows[1].sessionKeys, ["claude:a", "claude:b", "claude:c"])
        XCTAssertEqual(all.sessions["claude:a"]?.tokens.total, 30)
        XCTAssertEqual(all.sessions["claude:b"]?.tokens.total, 12)
    }

    func test_aSubagentsModelIsNotThatOfTheSession() throws {
        let own = part(hour, "s", tokens: 1, model: "own")
        var agent = part(hour + 900, "s", tokens: 2, model: "z"), same = part(hour, "s", tokens: 4, model: "own")
        (agent.isSubagent, same.isSubagent) = (true, true)
        for all in [joined([], with: [[own, agent, same]]), joined([], with: [[agent, same, own]]), joined([own, agent], with: [[agent]])] {
            XCTAssertEqual(all.sessions["s"]?.lastModel, "own")
        }
        XCTAssertEqual(joined([], with: [[own, agent, same]]).sessions["s"]?.tokens.total, 7)
        XCTAssertEqual(UsagePart.byDay([same, own]).values.first?.map(\.isSubagent), [false], "the session used it too")
        for part in [own, agent] { XCTAssertEqual(try JSONDecoder().decode(UsagePart.self, from: JSONEncoder().encode(part)), part) }
        XCTAssertEqual((try JSONSerialization.jsonObject(with: JSONEncoder().encode(own)) as? [Any])?.count, 12, "as before")
    }

    func test_lastModelUsesTheLatestQuarterAcrossMacs() {
        let early = part(hour, "s", tokens: 1, model: "early")
        let later = part(hour + 900, "s", tokens: 2, model: "later")
        let sameTime = part(hour + 900, "s", tokens: 3, model: "z")
        XCTAssertEqual(joined([early], with: [[later]]).sessions["s"]?.lastModel, "later")
        XCTAssertEqual(joined([later], with: [[early, sameTime]]).sessions["s"]?.lastModel, "later")
        for parts in [[early, later, sameTime], [sameTime, later, early]] {
            let usage = joined([], with: parts.map { [$0] }).sessions["s"]
            XCTAssertEqual(usage?.lastModel, "z")
            XCTAssertEqual(usage?.tokens.total, 6)
        }
    }

    func test_rejectsInvalidPartTimes() throws {
        for start in [Int.min, 0, 253_402_214_400, 253_402_300_800, 4_000_000_000_000, Int.max] {
            let data = try JSONEncoder().encode(part(start, "s", tokens: 1))
            XCTAssertThrowsError(try JSONDecoder().decode(UsagePart.self, from: data))
        }
    }

    func test_rejectsInvalidPartCounts() throws {
        for field in [4, 5, 6, 7, 8, 10, 11] {
            for count in [-1, Int.max] {
                var fields: [Any] = [hour, "claude", "m", "s", 1, 1, 1, 1, 1, 0, 1, 4]
                fields[field] = count
                let data = try JSONSerialization.data(withJSONObject: fields)
                XCTAssertThrowsError(try JSONDecoder().decode(UsagePart.self, from: data))
            }
        }
    }

    func test_copiedLogsCountOnce() {
        let same = part(hour, "claude:a", tokens: 10)
        // It went on there after the copy, and the prices were newer.
        let grown = part(hour + 900, "claude:a", tokens: 30, requests: 3, cost: 4)
        var dearer = same
        dearer.amount.cost = 9
        let all = joined([same, part(hour + 900, "claude:a", tokens: 10)], with: [[dearer, grown], [same, grown]])
        XCTAssertEqual(all.rows.map(\.tokens.total), [40])
        XCTAssertEqual(all.rows.map(\.requests), [4])
        XCTAssertEqual(all.rows.map(\.cost), [5])
        XCTAssertEqual(all.sessions["claude:a"]?.requests, 4)
        // Without a session nobody knows whether they are the same.
        let unknown = part(hour, "", tokens: 10)
        XCTAssertEqual(joined([unknown], with: [[unknown]]).rows.map(\.tokens.total), [20])
    }

    func test_partsAreTheSameHoweverTheyWereAddedUp() throws {
        let parts = [part(hour, "claude:a", tokens: 1, cost: 0.1), part(hour, "claude:a", tokens: 2, cost: 0.2), part(-1, "claude:b", tokens: 3)]
        let days = UsagePart.byDay(parts)
        XCTAssertEqual(days, UsagePart.byDay(parts.reversed()))
        XCTAssertEqual(days.keys.sorted(), [-1, 20_814])
        XCTAssertEqual(days[20_814]?.map(\.amount.cost), [0.3])
        let line = String(decoding: try JSONEncoder().encode(try XCTUnwrap(days[20_814])), as: UTF8.self)
        XCTAssertEqual(line, #"[[1798383600,"claude","m","claude:a",2,3,0,0,0,0.3,2,3]]"#)
        XCTAssertEqual(try JSONDecoder().decode([UsagePart].self, from: Data(line.utf8)), days[20_814])
    }
}

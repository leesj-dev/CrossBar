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
        var report = UsageReport(rows: [], events: [], skipped: 0, timeZone: zone, updatedAt: .distantPast)
            .adding([UsagePart.byDay(parts)])
        report.parts = UsagePart.byDay(parts)
        return report
    }

    func test_theUsageOfOtherMacsIsAddedToTheHoursOfThisTimeZone() {
        let own = report([part(hour - 900, "claude:a", tokens: 10), part(hour, "claude:a", tokens: 20)], zone: "Asia/Seoul")
        let all = own.adding([
            UsagePart.byDay([part(hour + 900, "claude:b", tokens: 5, cost: nil), part(hour + 1_800, "claude:b", tokens: 7, model: "n")]),
            UsagePart.byDay([part(hour + 2_700, "claude:c", tokens: 1)])
        ])
        XCTAssertEqual(all.rows.map(\.date.rawValue), ["2026-12-27", "2026-12-28", "2026-12-28"])
        XCTAssertEqual(all.rows.map(\.model), ["m", "m", "n"])
        XCTAssertEqual(all.rows.map(\.tokens.total), [10, 26, 7])
        XCTAssertEqual(all.rows.map(\.cost), [1, 2, 1])
        XCTAssertEqual(all.rows.map(\.unpricedRequests), [0, 1, 0])
        XCTAssertEqual(all.rows[1].sessionKeys, ["claude:a", "claude:b", "claude:c"])
        XCTAssertEqual(all.sessions["claude:a"]?.tokens.total, 30)
        XCTAssertEqual(all.sessions["claude:b"]?.tokens.total, 12)
    }

    func test_copiedLogsCountOnce() {
        let same = part(hour, "claude:a", tokens: 10)
        // It went on there after the copy, and the prices were newer.
        let grown = part(hour + 900, "claude:a", tokens: 30, requests: 3, cost: 4)
        var dearer = same
        dearer.amount.cost = 9
        let own = report([same, part(hour + 900, "claude:a", tokens: 10)])
        let all = own.adding([UsagePart.byDay([dearer, grown]), UsagePart.byDay([same, grown])])
        XCTAssertEqual(all.rows.map(\.tokens.total), [40])
        XCTAssertEqual(all.rows.map(\.requests), [4])
        XCTAssertEqual(all.rows.map(\.cost), [5])
        XCTAssertEqual(all.sessions["claude:a"]?.requests, 4)
        // Without a session nobody knows whether they are the same.
        let unknown = part(hour, "", tokens: 10)
        XCTAssertEqual(report([unknown]).adding([UsagePart.byDay([unknown])]).rows.map(\.tokens.total), [20])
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

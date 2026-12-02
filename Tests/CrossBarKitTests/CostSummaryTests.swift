import CrossBarUsage
import XCTest
@testable import CrossBarKit

final class CostSummaryTests: XCTestCase {
    private let seoul = TimeZone(identifier: "Asia/Seoul")!
    /// 2026-11-11T12:00+09:00
    private let now = ISO8601DateFormatter().date(from: "2026-11-11T12:00:00+09:00")!

    private func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    private func row(
        _ harness: Harness, _ model: String, _ hourStart: String,
        input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0, requests: Int = 1
    ) -> UsageRow {
        let start = date(hourStart)
        return UsageRow(
            harness: harness, model: model, hourStart: start,
            date: CrossBarUsage.UsageDay(date: start, timeZone: seoul), requests: requests,
            tokens: TokenCounts(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite)).priced()
    }

    private func report(_ rows: [UsageRow]) -> UsageReport {
        UsageReport(rows: rows, events: [], skipped: 0, timeZone: seoul.identifier, updatedAt: now)
    }

    private func make(_ report: UsageReport, _ period: CostPeriod = .today) -> CostTotal {
        CostSummary.make(report: report, period: period, now: now, timeZone: seoul)
    }

    private let claudeToday = "2026-11-11T09:00:00+09:00"

    func test_periodsUseLocalCalendar() {
        let rows = [
            row(.claude, "claude-opus-5-5", "2026-11-10T23:30:00+09:00", input: 1_000_000),
            row(.claude, "claude-opus-5-5", "2026-10-13T00:00:00+09:00", input: 1_000_000),
            row(.claude, "claude-opus-5-5", "2026-10-12T23:00:00+09:00", input: 1_000_000)
        ]
        let r = report(rows)
        XCTAssertEqual(make(r, .yesterday).slices.first?.tokenCount, 1_000_000)
        XCTAssertTrue(make(r, .today).slices.isEmpty)
        XCTAssertEqual(make(r, .last30).slices.first?.tokenCount, 2_000_000, "Oct 13 is the 29th day back; Oct 12 is outside")
    }

    func test_slicePerHarnessWithCostAndTokens() throws {
        let r = report([
            row(.codex, "gpt-5.5", claudeToday, output: 1_000_000),
            row(.claude, "claude-opus-5-5", claudeToday, input: 1_000_000)
        ])
        let total = make(r)
        XCTAssertEqual(total.slices.map(\.source), [.claude, .codex], "fixed order: Claude then Codex")
        let claude = try XCTUnwrap(total.slices.first)
        XCTAssertEqual(claude.amountUSD, 4.0, accuracy: 1e-9)
        XCTAssertEqual(claude.tokenCount, 1_000_000)
        XCTAssertEqual(claude.pricedTokenCount, 1_000_000)
        XCTAssertFalse(claude.estimated)
        XCTAssertEqual(total.slices[1].amountUSD, 30.0, accuracy: 1e-9)
    }

    func test_unpricedTokensMarkSliceEstimated() throws {
        let priced = row(.claude, "claude-opus-5-5", claudeToday, input: 1_000_000)
        let base = try XCTUnwrap(make(report([priced])).slices.first)
        let withUnpriced = try XCTUnwrap(
            make(report([priced, row(.claude, "not-a-model", claudeToday, input: 1000)])).slices.first)
        XCTAssertEqual(withUnpriced.tokenCount, base.tokenCount + 1000)
        XCTAssertEqual(withUnpriced.amountUSD, base.amountUSD)
        XCTAssertEqual(withUnpriced.pricedTokenCount, base.pricedTokenCount)
        XCTAssertFalse(base.estimated)
        XCTAssertTrue(withUnpriced.estimated)
    }

    func test_autoReviewExcluded() {
        let r = report([row(.codex, "codex-auto-review", claudeToday, input: 5_000_000, output: 1_000_000)])
        XCTAssertTrue(make(r).slices.isEmpty)
        let mixed = report([
            row(.codex, "codex-auto-review", claudeToday, output: 1_000_000),
            row(.codex, "gpt-5.5", claudeToday, output: 1_000_000)
        ])
        XCTAssertEqual(make(mixed).slices.first?.tokenCount, 1_000_000)
        XCTAssertFalse(make(mixed).slices[0].estimated)
    }

    func test_emptyReportShowsEmptyState() {
        let total = make(.empty)
        XCTAssertTrue(total.slices.isEmpty)
        for metric in CostMetric.allCases {
            XCTAssertTrue(total.projection(for: metric).isEmpty)
        }
    }

    func test_costPerMtokUsesPricedTokensOnly() throws {
        let r = report([
            row(.claude, "claude-opus-5-5", claudeToday, input: 1_000_000),
            row(.claude, "not-a-model", claudeToday, input: 3_000_000)
        ])
        let total = make(r)
        let slice = try XCTUnwrap(total.slices.first)
        let projection = total.projection(for: .costPerMtok)
        XCTAssertEqual(projection.centerValue, slice.amountUSD / (slice.pricedTokenCount / 1e6), accuracy: 1e-9)
        XCTAssertEqual(projection.centerValue, 4.0, accuracy: 1e-9)
        XCTAssertTrue(projection.isEstimated)
    }

    func test_projectionRanksSlicesAndSumsCenter() {
        let r = report([
            row(.claude, "claude-opus-5-5", claudeToday, input: 1_000_000),
            row(.codex, "gpt-5.5", claudeToday, output: 1_000_000)
        ])
        let cost = make(r).projection(for: .cost)
        XCTAssertEqual(cost.slices.map(\.source), [.codex, .claude])
        XCTAssertEqual(cost.centerValue, 34.0, accuracy: 1e-9)
        let tokens = make(r).projection(for: .tokens)
        XCTAssertEqual(tokens.centerValue, 2_000_000)
        XCTAssertFalse(tokens.isEstimated)
    }

    func test_unpricedOnlySliceHasTokensButNoCostOrRate() {
        let r = report([row(.claude, "not-a-model", claudeToday, input: 1000)])
        let total = make(r)
        XCTAssertTrue(total.projection(for: .cost).isEmpty)
        XCTAssertTrue(total.projection(for: .costPerMtok).isEmpty)
        XCTAssertEqual(total.projection(for: .tokens).centerValue, 1000)
    }
}

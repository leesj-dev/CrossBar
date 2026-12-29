import AppKit
import CrossBarUsage
import SwiftUI
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

final class ModelsTabModelTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!
    private let today = CrossBarUsage.UsageDay(rawValue: "2026-11-11")!

    private func row(
        _ model: String, _ day: String, input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0,
        requests: Int = 1, sessionKeys: Set<String> = []
    ) -> UsageRow {
        let d = CrossBarUsage.UsageDay(rawValue: day)!
        let hour = ISO8601DateFormatter().date(from: day + "T10:00:00Z")!
        return UsageRow(
            harness: .claude, model: model, hourStart: hour, date: d, requests: requests,
            tokens: TokenCounts(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite),
            sessionKeys: sessionKeys
        ).priced()
    }

    private func report(_ rows: [UsageRow]) -> UsageReport {
        UsageReport(rows: rows, events: [], skipped: 0, timeZone: "UTC", updatedAt: Date(timeIntervalSince1970: 1))
    }

    private func make(_ rows: [UsageRow], metric: ModelsMetric = .total, range: ModelsRange = .days7, hidden: Set<String> = []) -> ModelsTabModel {
        ModelsTabModel(report: report(rows), metric: metric, range: range, hiddenModels: hidden, today: today)
    }

    func test_rangeIncludesInactiveDays() {
        let m = make([row("claude-opus-4-6", "2026-11-11", input: 10)])
        XCTAssertEqual(m.start.rawValue, "2026-11-05")
        XCTAssertEqual(m.end, today)
        XCTAssertEqual(m.days.count, 7)
        XCTAssertEqual(m.days.first?.values, [:])
        XCTAssertEqual(m.days.last?.values["claude-opus-4.6"], 10)
    }

    func test_allTimeStartsAtEarliestRow() {
        let m = make([row("gpt-5.5", "2026-01-05", input: 1), row("gpt-5.5", "2026-11-01", input: 1)], range: .all)
        XCTAssertEqual(m.start.rawValue, "2026-01-05")
        XCTAssertEqual(make([], range: .all).start, today)
    }

    func test_groupsByCanonicalModelID() {
        let m = make([row("claude-opus-4-6", "2026-11-10", input: 5), row("Claude-Opus-4-6", "2026-11-11", input: 7)])
        XCTAssertEqual(m.models.map(\.modelID), ["claude-opus-4.6"])
        XCTAssertEqual(m.models.first?.value, 12)
    }

    func test_costMetricCountsUnpricedRequests() {
        let m = make([row("not-a-model", "2026-11-11", input: 100, requests: 3)], metric: .cost)
        XCTAssertEqual(m.models.count, 1)
        XCTAssertEqual(m.models[0].unpricedRequests, 3)
        XCTAssertEqual(m.models[0].value, 0)
        XCTAssertEqual(make([row("not-a-model", "2026-11-11", input: 100, requests: 3)]).models[0].unpricedRequests, 0)
    }

    func test_oldHiddenIDsHideTheMergedModels() {
        let defaults = UserDefaults(suiteName: "ModelsTabModelTests.\(UUID().uuidString)")!
        let old = ["claude-haiku-4.5-20251001", "anthropic/claude-sonnet-4.5"]
        defaults.set(old, forKey: ModelsSetting.hiddenKey)
        let rows = ["claude-haiku-4-5-20251001", "claude-haiku-4.5", "claude-sonnet-4-5"].map {
            row($0, "2026-11-11", input: 10)
        }
        let model = make(rows, hidden: ModelsSetting.hidden(defaults))
        XCTAssertEqual(model.models.count, 2)
        XCTAssertEqual(model.total, 0)
        XCTAssertEqual(defaults.stringArray(forKey: ModelsSetting.hiddenKey), old)
    }

    func test_hiddenModelsStayListedButLeaveTotals() {
        let rows = [row("gpt-5.5", "2026-11-11", input: 100), row("claude-opus-4-6", "2026-11-11", input: 30)]
        let m = make(rows, hidden: ["gpt-5.5"])
        XCTAssertEqual(m.models.map(\.modelID), ["gpt-5.5", "claude-opus-4.6"])
        XCTAssertEqual(m.models[0].value, 100)
        XCTAssertEqual(m.total, 30)
        XCTAssertEqual(m.days.last?.values, ["claude-opus-4.6": 30])
    }

    func test_averageDividesByCalendarDays() {
        let m = make([row("gpt-5.5", "2026-11-11", input: 300)], range: .days30)
        XCTAssertEqual(m.total, 300)
        XCTAssertEqual(m.average, 10)
    }

    func test_autoReviewExcluded() {
        let m = make([row("codex-auto-review", "2026-11-11", input: 99), row("gpt-5.5", "2026-11-11", input: 1)])
        XCTAssertEqual(m.models.map(\.modelID), ["gpt-5.5"])
        XCTAssertEqual(m.total, 1)
    }

    func test_orderIsValueDescendingThenID() {
        let m = make([row("b-model", "2026-11-11", input: 5), row("a-model", "2026-11-11", input: 5), row("c-model", "2026-11-11", input: 9)])
        XCTAssertEqual(m.models.map(\.modelID), ["c-model", "a-model", "b-model"])
    }

    func test_metricsPickTheirFieldAndOrder() {
        XCTAssertEqual(ModelsMetric.allCases, [.total, .requests, .sessions, .cost])
        let r = [row("gpt-5.5", "2026-11-11", input: 1, output: 2, cacheRead: 3, cacheWrite: 4, requests: 9, sessionKeys: ["claude:s1", "claude:s2"])]
        XCTAssertEqual(make(r, metric: .requests).total, 9)
        XCTAssertEqual(make(r, metric: .sessions).total, 2)
        XCTAssertEqual(make(r, metric: .total).total, Double(TokenCounts(input: 1, output: 2, cacheRead: 3, cacheWrite: 4).total))
    }

    func test_rowsOutsideRangeAreIgnored() {
        let m = make([row("gpt-5.5", "2026-11-04", input: 50)])
        XCTAssertTrue(m.models.isEmpty)
    }

    // MARK: - Settings, formatting, colors, buckets

    func test_settingsFallBackToDefaults() {
        XCTAssertEqual(ModelsSetting.metric(nil), .total)
        XCTAssertEqual(ModelsSetting.metric("bogus"), .total)
        XCTAssertEqual(ModelsSetting.metric("cost"), .cost)
        XCTAssertEqual(ModelsSetting.range(nil), .days30)
        XCTAssertEqual(ModelsSetting.range("bogus"), .days30)
        XCTAssertEqual(ModelsSetting.range("all"), .all)
        let defaults = UserDefaults(suiteName: "ModelsTabModelTests.\(UUID().uuidString)")!
        XCTAssertEqual(ModelsSetting.hidden(defaults), [])
        ModelsSetting.saveHidden(["b", "a"], to: defaults)
        XCTAssertEqual(defaults.stringArray(forKey: ModelsSetting.hiddenKey), ["a", "b"])
        XCTAssertEqual(ModelsSetting.hidden(defaults), ["a", "b"])
    }

    func test_costFormat() {
        XCTAssertEqual(ModelsFormat.cost(1234.56), "$1,234.56")
        XCTAssertEqual(ModelsFormat.cost(0.004), "<$0.01")
        XCTAssertEqual(ModelsFormat.cost(0), "$0.00")
    }

    func test_bucketsKeepEveryDayAndCapTheCount() {
        XCTAssertEqual(ModelsTabModel.buckets(dayCount: 3, maxBuckets: 10).count, 3)
        let b = ModelsTabModel.buckets(dayCount: 1000, maxBuckets: 100)
        XCTAssertEqual(b.count, 100)
        XCTAssertEqual(b.first?.lowerBound, 0)
        XCTAssertEqual(b.last?.upperBound, 1000)
        XCTAssertEqual(zip(b, b.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound }, true)
        XCTAssertTrue(ModelsTabModel.buckets(dayCount: 0, maxBuckets: 5).isEmpty)
    }

    func test_allTimeWithOnlyFutureRowsStartsToday() {
        let m = make([row("gpt-5.5", "2026-12-01", input: 5)], range: .all)
        XCTAssertEqual(m.start, today)
        XCTAssertTrue(m.models.isEmpty)
        let future = make([row("gpt-5.5", "2026-11-12", input: 5), row("gpt-5.5", "2026-11-11", input: 2)])
        XCTAssertEqual(future.total, 2)
    }

    func test_pricedCostNumerics() {
        let rows = [
            row("claude-opus-5-5", "2026-11-10", input: 1_000_000, output: 500_000),
            row("claude-opus-5-5", "2026-11-11", input: 500_000),
            row("gpt-5.5", "2026-11-11", input: 2_000_000, output: 100_000)
        ]
        let m = make(rows, metric: .cost)
        // opus: 4 + 10 + 2 = 16; gpt: 10 + 3 = 13
        XCTAssertEqual(m.models.map(\.modelID), ["claude-opus-5.5", "gpt-5.5"])
        XCTAssertEqual(m.models[0].value, 16, accuracy: 1e-9)
        XCTAssertEqual(m.models[1].value, 13, accuracy: 1e-9)
        XCTAssertEqual(m.days[5].values["claude-opus-5.5"] ?? 0, 14, accuracy: 1e-9)
        XCTAssertEqual(m.total, 29, accuracy: 1e-9)
        XCTAssertFalse(m.costUnavailable)
    }

    func test_hiddenUnpricedStaysOnRowButNotInVisibleTotals() {
        let rows = [row("not-a-model", "2026-11-11", input: 1, requests: 4), row("gpt-5.5", "2026-11-11", input: 1_000_000)]
        let m = make(rows, metric: .cost, hidden: ["not-a-model"])
        XCTAssertEqual(m.models.first { $0.modelID == "not-a-model" }?.unpricedRequests, 4)
        XCTAssertEqual(m.visibleUnpricedRequests, 0)
        XCTAssertEqual(m.days.last?.unpricedRequests, 0)
        XCTAssertFalse(m.costUnavailable)
    }

    func test_costUnavailableWhenEverythingIsUnpriced() {
        let m = make([row("not-a-model", "2026-11-11", input: 1, requests: 2)], metric: .cost)
        XCTAssertTrue(m.costUnavailable)
        XCTAssertEqual(m.days.last?.unpricedRequests, 2)
        XCTAssertFalse(make([row("not-a-model", "2026-11-11", input: 1, requests: 2)]).costUnavailable)
    }

    func test_axisTicksAreRoundWholeAndUnique() {
        XCTAssertEqual(ModelsAxis.ticks(maximum: 1, metric: .requests).map(\.label), ["0", "1"])
        XCTAssertEqual(ModelsAxis.ticks(maximum: 3, metric: .requests).map(\.value), [0, 1, 2, 3])
        XCTAssertEqual(ModelsAxis.ticks(maximum: 5, metric: .requests).map(\.value), [0, 1, 2, 3, 4, 5])
        XCTAssertEqual(ModelsAxis.ticks(maximum: 0, metric: .total).map(\.label), ["0"])
        XCTAssertEqual(ModelsAxis.ticks(maximum: 24_600, metric: .total).map(\.label), ["0", "5K", "10K", "15K", "20K", "25K"])
        XCTAssertEqual(ModelsAxis.ticks(maximum: 12_345_678, metric: .total).map(\.label), ["0", "2.5M", "5M", "7.5M", "10M", "12.5M"])
        XCTAssertEqual(ModelsAxis.ticks(maximum: 9_000_000, metric: .total).map(\.label), ["0", "2M", "4M", "6M", "8M", "10M"])
        XCTAssertEqual(ModelsAxis.ticks(maximum: 105_000_000, metric: .total).map(\.label), ["0", "30M", "60M", "90M", "120M"])
        XCTAssertEqual(ModelsAxis.ticks(maximum: 1_020_000_000, metric: .total).map(\.label), ["0", "300M", "600M", "900M", "1.2B"])
        XCTAssertEqual(ModelsAxis.ticks(maximum: 210_000_000, metric: .total).map(\.label), ["0", "60M", "120M", "180M", "240M"])
        XCTAssertEqual(ModelsAxis.ticks(maximum: 3_100_000_000, metric: .total).map(\.label), ["0", "800M", "1.6B", "2.4B", "3.2B"])
        let labels = ModelsAxis.ticks(maximum: 5, metric: .total).map(\.label)
        XCTAssertEqual(Set(labels).count, labels.count)
    }

    func test_dateTicksAreVisuallyEvenlySpaced() {
        XCTAssertEqual(
            ModelsAxis.dateTicks(dayCount: 0, plotMinX: 20, plotWidth: 300, firstLabelWidth: 26, lastLabelWidth: 26),
            [])
        XCTAssertEqual(
            ModelsAxis.dateTicks(dayCount: 1, plotMinX: 20, plotWidth: 300, firstLabelWidth: 26, lastLabelWidth: 26),
            [ModelsAxis.DateTick(dayIndex: 0, x: 170, anchor: .center)])

        for dayCount in [14, 30, 90] {
            let ticks = ModelsAxis.dateTicks(
                dayCount: dayCount, plotMinX: 20, plotWidth: 300, firstLabelWidth: 26, lastLabelWidth: 26)
            XCTAssertEqual(ticks.count, 5)
            XCTAssertEqual(ticks.first?.dayIndex, 0)
            XCTAssertEqual(ticks.last?.dayIndex, dayCount - 1)
            XCTAssertEqual(ticks.first?.anchor, .leading)
            XCTAssertEqual(ticks.last?.anchor, .trailing)
            let centers = ticks.map { tick -> Double in
                switch tick.anchor {
                case .leading: tick.x + 13
                case .trailing: tick.x - 13
                default: tick.x
                }
            }
            let gaps = zip(centers, centers.dropFirst()).map { $1 - $0 }
            for gap in gaps {
                XCTAssertEqual(gap, 68.5, accuracy: 1e-6, "center-to-center spacing must be equal for \(dayCount) days")
            }
        }
    }

    func test_dateTicksLabelEveryDayUnderItsBarWhenTheyFit() {
        for dayCount in [2, 5, 7] {
            let ticks = ModelsAxis.dateTicks(
                dayCount: dayCount, plotMinX: 20, plotWidth: 300, firstLabelWidth: 26, lastLabelWidth: 26)
            XCTAssertEqual(ticks.map(\.dayIndex), Array(0..<dayCount))
            for tick in ticks {
                XCTAssertEqual(tick.anchor, .center)
                XCTAssertEqual(tick.x, 20 + (Double(tick.dayIndex) + 0.5) * 300 / Double(dayCount), accuracy: 1e-6)
            }
        }
        // Too narrow for seven labels: back to the evenly spaced five.
        XCTAssertEqual(
            ModelsAxis.dateTicks(dayCount: 7, plotMinX: 20, plotWidth: 200, firstLabelWidth: 26, lastLabelWidth: 26).count, 5)
    }

    func test_costAxisLabels() {
        XCTAssertEqual(ModelsAxis.label(12_345, .cost), "$12.3K")
        XCTAssertEqual(ModelsAxis.label(950, .cost), "$950")
        XCTAssertEqual(ModelsAxis.label(0.5, .cost), "$0.50")
        XCTAssertEqual(ModelsAxis.label(25, .cost), "$25")
        XCTAssertEqual(ModelsAxis.label(0, .cost), "$0")
        XCTAssertEqual(ModelsAxis.ticks(maximum: 0.004, metric: .cost).map(\.label), ["$0", "$0.01"], "steps are whole cents")
        XCTAssertEqual(ModelsAxis.ticks(maximum: 0.07, metric: .cost).map(\.label), ["$0", "$0.02", "$0.04", "$0.06", "$0.08"])
        XCTAssertEqual(ModelsAxis.ticks(maximum: 38.2, metric: .cost).map(\.label), ["$0", "$10", "$20", "$30", "$40"])
    }

    func test_tooltipPlacement() {
        let container = CGSize(width: 340, height: 150)
        let size = CGSize(width: 120, height: 80)
        XCTAssertEqual(ChartTooltipPlacement.origin(anchor: CGPoint(x: 50, y: 20), size: size, container: container), CGPoint(x: 62, y: 20))
        XCTAssertEqual(ChartTooltipPlacement.origin(anchor: CGPoint(x: 300, y: 20), size: size, container: container).x, 168)
        XCTAssertEqual(ChartTooltipPlacement.origin(anchor: CGPoint(x: 50, y: 0), size: size, container: container).y, 8)
        XCTAssertEqual(ChartTooltipPlacement.origin(anchor: CGPoint(x: 50, y: 140), size: size, container: container).y, 62)
        let wide = CGSize(width: 250, height: 80)
        let o = ChartTooltipPlacement.origin(anchor: CGPoint(x: 170, y: 20), size: wide, container: container)
        XCTAssertGreaterThanOrEqual(o.x, 8)
        XCTAssertLessThanOrEqual(o.x + wide.width, 332)
    }

    // MARK: hourly drill-down

    private func hourRow(_ model: String, _ iso: String, day: String, zone: TimeZone, input: Int, requests: Int = 1) -> UsageRow {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let instant = ISO8601DateFormatter().date(from: iso)!
        let hour = calendar.dateInterval(of: .hour, for: instant)!.start
        return UsageRow(
            harness: .claude, model: model, hourStart: hour, date: CrossBarUsage.UsageDay(rawValue: day)!,
            requests: requests, tokens: TokenCounts(input: input, output: 0, cacheRead: 0, cacheWrite: 0)).priced()
    }

    private func hourly(_ rows: [UsageRow], day: String, zone: TimeZone, metric: ModelsMetric = .total, hidden: Set<String> = []) -> ModelsTabModel {
        ModelsTabModel(
            report: report(rows), metric: metric, range: .days7, hiddenModels: hidden, today: today,
            focusDay: CrossBarUsage.UsageDay(rawValue: day)!, timeZone: zone)
    }

    func test_hourlyModelHasTwentyFourClockHoursOfThatDayOnly() {
        let rows = [
            hourRow("gpt-5.5", "2026-11-10T00:15:00Z", day: "2026-11-10", zone: utc, input: 4),
            hourRow("gpt-5.5", "2026-11-10T14:59:00Z", day: "2026-11-10", zone: utc, input: 6),
            hourRow("claude-opus-4-6", "2026-11-10T14:01:00Z", day: "2026-11-10", zone: utc, input: 3),
            hourRow("gpt-5.5", "2026-11-11T14:00:00Z", day: "2026-11-11", zone: utc, input: 100)
        ]
        let m = hourly(rows, day: "2026-11-10", zone: utc)
        XCTAssertTrue(m.isHourly)
        XCTAssertEqual(m.days.count, 24)
        XCTAssertEqual(m.days.map(\.hour), Array(0..<24))
        XCTAssertEqual(m.start.rawValue, "2026-11-10")
        XCTAssertEqual(m.end.rawValue, "2026-11-10")
        XCTAssertEqual(m.days[0].values, ["gpt-5.5": 4])
        XCTAssertEqual(m.days[14].values, ["gpt-5.5": 6, "claude-opus-4.6": 3])
        XCTAssertEqual(m.total, 13, "the next day's usage stays out")
        XCTAssertEqual(m.models.map(\.modelID), ["gpt-5.5", "claude-opus-4.6"])
        XCTAssertEqual(m.average, 13.0 / 24)
    }

    func test_hourlyHiddenModelsAndUnpricedCostFollowTheDailyRules() {
        let rows = [
            hourRow("gpt-5.5", "2026-11-10T09:00:00Z", day: "2026-11-10", zone: utc, input: 10),
            hourRow("not-a-model", "2026-11-10T09:10:00Z", day: "2026-11-10", zone: utc, input: 10, requests: 2)
        ]
        let hidden = hourly(rows, day: "2026-11-10", zone: utc, hidden: ["gpt-5.5"])
        XCTAssertEqual(hidden.models.count, 2)
        XCTAssertNil(hidden.days[9].values["gpt-5.5"])
        let cost = hourly(rows, day: "2026-11-10", zone: utc, metric: .cost)
        XCTAssertEqual(cost.days[9].unpricedRequests, 2)
    }

    func test_hourlySpringForwardDayLeavesTheSkippedHourEmpty() {
        let ny = TimeZone(identifier: "America/New_York")!
        // 2026-03-08: 02:00 EST jumps to 03:00 EDT, so the day has 23 hours.
        let rows = [
            hourRow("gpt-5.5", "2026-03-08T06:30:00Z", day: "2026-03-08", zone: ny, input: 1), // 01:30 EST
            hourRow("gpt-5.5", "2026-03-08T07:30:00Z", day: "2026-03-08", zone: ny, input: 2) // 03:30 EDT
        ]
        let m = hourly(rows, day: "2026-03-08", zone: ny)
        XCTAssertEqual(m.days.count, 24)
        XCTAssertEqual(m.days[1].values["gpt-5.5"], 1)
        XCTAssertEqual(m.days[2].values, [:])
        XCTAssertEqual(m.days[3].values["gpt-5.5"], 2)
        XCTAssertEqual(m.total, 3)
    }

    func test_hourlyFallBackDayMergesTheRepeatedHour() {
        let ny = TimeZone(identifier: "America/New_York")!
        // 2026-11-01: 01:00–02:00 happens twice (EDT, then EST), so the day has 25 hours.
        let rows = [
            hourRow("gpt-5.5", "2026-11-01T05:30:00Z", day: "2026-11-01", zone: ny, input: 1), // 01:30 EDT
            hourRow("gpt-5.5", "2026-11-01T06:30:00Z", day: "2026-11-01", zone: ny, input: 2), // 01:30 EST
            hourRow("gpt-5.5", "2026-11-01T07:30:00Z", day: "2026-11-01", zone: ny, input: 4) // 02:30 EST
        ]
        XCTAssertNotEqual(rows[0].hourStart, rows[1].hourStart)
        let m = hourly(rows, day: "2026-11-01", zone: ny)
        XCTAssertEqual(m.days.count, 24)
        XCTAssertEqual(m.days[1].values["gpt-5.5"], 3)
        XCTAssertEqual(m.days[2].values["gpt-5.5"], 4)
        XCTAssertEqual(m.total, 7, "no hour is lost from the day's total")
    }

    func test_clickFractionMapsToTheDayUnderThePointer() {
        XCTAssertEqual(ModelsTabModel.dayIndex(atFraction: 0, dayCount: 30), 0)
        XCTAssertEqual(ModelsTabModel.dayIndex(atFraction: 1, dayCount: 30), 29)
        XCTAssertEqual(ModelsTabModel.dayIndex(atFraction: 0.5, dayCount: 7), 3)
        XCTAssertEqual(ModelsTabModel.dayIndex(atFraction: 0.999, dayCount: 7), 6)
        XCTAssertNil(ModelsTabModel.dayIndex(atFraction: -0.01, dayCount: 7))
        XCTAssertNil(ModelsTabModel.dayIndex(atFraction: 1.01, dayCount: 7))
        XCTAssertNil(ModelsTabModel.dayIndex(atFraction: 0.5, dayCount: 0))
        XCTAssertNil(ModelsTabModel.dayIndex(atFraction: .nan, dayCount: 7))
    }

    func test_clickInsideABucketPicksTheDayNotTheBucketStart() {
        // 1000 days in 296 bars: each bar covers three or four days.
        let dayCount = 1000
        let buckets = ModelsTabModel.buckets(dayCount: dayCount, maxBuckets: 296)
        let bucket = buckets[100]
        XCTAssertGreaterThan(bucket.count, 1)
        let lastDay = bucket.upperBound - 1
        let fraction = (Double(lastDay) + 0.5) / Double(dayCount)
        let index = ModelsTabModel.dayIndex(atFraction: fraction, dayCount: dayCount)
        XCTAssertEqual(index, lastDay)
        XCTAssertTrue(bucket.contains(index!), "the picked day lies in the bar under the pointer")
    }

    @MainActor
    func test_escapeLeavesTheHourlyViewBeforeClosingThePopover() {
        let popover = PopoverState()
        popover.dashboardTab = .models
        popover.modelsFocusDay = CrossBarUsage.UsageDay(rawValue: "2026-11-10")
        XCTAssertTrue(popover.back())
        XCTAssertNil(popover.modelsFocusDay)
        XCTAssertFalse(popover.back(), "a second Esc falls through and closes the popover")

        popover.modelsFocusDay = CrossBarUsage.UsageDay(rawValue: "2026-11-10")
        popover.dashboardTab = .usage
        XCTAssertFalse(popover.back(), "a day left over from the Models tab does not swallow Esc on another tab")
        popover.reset()
        XCTAssertNil(popover.modelsFocusDay)
    }

    func test_sessionsMetricCountsDistinctSessionsAcrossPeriodAndPerDay() {
        // s1 uses both opus and sonnet on Nov 10, and opus again on Nov 11.
        // s2 uses sonnet on Nov 11.
        let rows = [
            row("claude-opus-4-6", "2026-11-10", sessionKeys: ["claude:s1"]),
            row("claude-sonnet-4-6", "2026-11-10", sessionKeys: ["claude:s1"]),
            row("claude-opus-4-6", "2026-11-11", sessionKeys: ["claude:s1"]),
            row("claude-sonnet-4-6", "2026-11-11", sessionKeys: ["claude:s2"])
        ]
        let m = make(rows, metric: .sessions, range: .days7)
        // Total distinct sessions in period: s1 and s2 = 2 (not 1+1+1+1 = 4).
        XCTAssertEqual(m.total, 2)
        // Per-model distinct sessions in period: opus has [s1] = 1, sonnet has [s1, s2] = 2.
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: m.models.map { ($0.modelID, $0.value) }), [
            "claude-sonnet-4.6": 2,
            "claude-opus-4.6": 1
        ])
        // Nov 10 had 1 distinct session (s1), Nov 11 had 2 distinct sessions (s1, s2); 7-day average = 3 / 7.
        XCTAssertEqual(m.days[5].values, ["claude-opus-4.6": 1, "claude-sonnet-4.6": 1])
        XCTAssertEqual(m.days[5].sessionKeys, ["claude:s1"])
        XCTAssertEqual(m.days[6].values, ["claude-opus-4.6": 1, "claude-sonnet-4.6": 1])
        XCTAssertEqual(m.days[6].sessionKeys, ["claude:s1", "claude:s2"])
        XCTAssertEqual(m.average, 3.0 / 7.0, accuracy: 1e-9)

        // Hiding sonnet keeps s1 (via opus) and drops s2; model list still shows both totals.
        let hiddenSonnet = make(rows, metric: .sessions, range: .days7, hidden: ["claude-sonnet-4.6"])
        XCTAssertEqual(hiddenSonnet.total, 1)
        XCTAssertEqual(hiddenSonnet.days[5].sessionKeys, ["claude:s1"])
        XCTAssertEqual(hiddenSonnet.days[6].sessionKeys, ["claude:s1"])
        XCTAssertEqual(hiddenSonnet.average, 2.0 / 7.0, accuracy: 1e-9)
        XCTAssertEqual(hiddenSonnet.models.count, 2)
    }

    func test_last24hBucketsTrailingHoursAndFormatsDayTitles() {
        let now = ISO8601DateFormatter().date(from: "2026-11-11T15:20:00Z")!
        let rows = [
            hourRow("gpt-5.5", "2026-11-10T16:10:00Z", day: "2026-11-10", zone: utc, input: 40),
            hourRow("gpt-5.5", "2026-11-10T15:10:00Z", day: "2026-11-10", zone: utc, input: 99),
            hourRow("gpt-5.5", "2026-11-11T14:05:00Z", day: "2026-11-11", zone: utc, input: 60)
        ]
        let m = ModelsTabModel(
            report: report(rows), metric: .total, range: .hours24, hiddenModels: [],
            today: today, timeZone: utc, now: now)
        XCTAssertTrue(m.isHourly)
        XCTAssertTrue(m.isRolling24h)
        XCTAssertEqual(m.days.count, 24)
        XCTAssertEqual(m.days.first?.hour, 16)
        XCTAssertEqual(m.days.last?.hour, 15)
        XCTAssertEqual(m.total, 100)
        XCTAssertEqual(m.days[0].values["gpt-5.5"], 40)
        XCTAssertEqual(m.days[22].values["gpt-5.5"], 60)

        XCTAssertEqual(ModelsTabView.title(today, today: today), "Today")
        XCTAssertEqual(ModelsTabView.title(today.adding(days: -1), today: today), "Yesterday")
        XCTAssertEqual(ModelsTabView.title(CrossBarUsage.UsageDay(rawValue: "2026-12-02")!, today: today), "2026/12/02 Wed")
    }

    func test_focusBaseValueUsesP95And29PercentRule() {
        let yesterday = today.adding(days: -1)
        let earlier = today.adding(days: -3)
        let rows = [
            hourRow("gpt-5.5", "2026-11-08T01:00:00Z", day: earlier.rawValue, zone: utc, input: 30),
            hourRow("gpt-5.5", "2026-11-08T02:00:00Z", day: earlier.rawValue, zone: utc, input: 30),
            hourRow("gpt-5.5", "2026-11-08T03:00:00Z", day: earlier.rawValue, zone: utc, input: 30),
            hourRow("gpt-5.5", "2026-11-10T10:00:00Z", day: yesterday.rawValue, zone: utc, input: 60),
            hourRow("gpt-5.5", "2026-11-11T09:00:00Z", day: today.rawValue, zone: utc, input: 20)
        ]
        for focus in [today, yesterday, earlier] {
            let m = ModelsTabModel(
                report: report(rows), metric: .total, range: .days7, hiddenModels: [],
                today: today, focusDay: focus, timeZone: utc)
            XCTAssertNotNil(m.focusBaseValue)
            XCTAssertEqual(m.focusBaseValue ?? 0, 54.0, accuracy: 0.01)
        }
        XCTAssertEqual(ModelsTabModel.focusAxisTarget(dayMax: 60, baseTop: 100, lowRatio: 0.2), 100)
        XCTAssertEqual(ModelsTabModel.focusAxisTarget(dayMax: 300, baseTop: 100, lowRatio: 0.2), 300)
        XCTAssertEqual(ModelsTabModel.focusAxisTarget(dayMax: 4, baseTop: 100, lowRatio: 0.2), 20, accuracy: 1e-6)
    }

    func test_segmentLayoutKeepsUniformGapsForTinyMiddleSegment() {
        let values = [30.0, 50.0, 0.4, 35.0, 15.0]
        let plotMaxY: CGFloat = 158
        let layout = DailyTimelineChart.segmentLayout(
            values: values, scale: 150, plotHeight: 150, plotMaxY: plotMaxY)
        XCTAssertEqual(layout.count, 5)
        XCTAssertEqual(layout[0].y + layout[0].height, plotMaxY, accuracy: 1e-4)
        XCTAssertEqual(layout[4].y, plotMaxY - 130.4, accuracy: 1e-4)
        for span in layout {
            XCTAssertGreaterThanOrEqual(span.height, DailyTimelineChart.minSegmentHeight - 1e-4)
        }
        for i in 1..<layout.count {
            let gap = layout[i - 1].y - (layout[i].y + layout[i].height)
            XCTAssertEqual(gap, DailyTimelineChart.segmentGap, accuracy: 1e-4)
        }
    }

    func test_segmentLayoutLeavesNormalSegmentsProportional() {
        let values = [30.0, 50.0, 35.0, 15.0]
        let plotMaxY: CGFloat = 158
        let layout = DailyTimelineChart.segmentLayout(
            values: values, scale: 150, plotHeight: 150, plotMaxY: plotMaxY)
        XCTAssertEqual(layout[0].y + layout[0].height, plotMaxY, accuracy: 1e-4)
        XCTAssertEqual(layout[3].y, plotMaxY - 130, accuracy: 1e-4)
        for i in 1..<layout.count {
            XCTAssertEqual(layout[i - 1].y - (layout[i].y + layout[i].height), DailyTimelineChart.segmentGap, accuracy: 1e-4)
        }
        let ratio = layout[1].height / layout[0].height
        XCTAssertEqual(ratio, 50.0 / 30.0, accuracy: 1e-4)
    }

    func test_segmentLayoutShrinksGapsWhenBarIsTooShortForFullGaps() {
        let layout = DailyTimelineChart.segmentLayout(
            values: [1, 1, 1], scale: 100, plotHeight: 100, plotMaxY: 158)
        // Total height is 3pt for 3 segments at 1pt minHeight -> 0pt gaps, no overlap.
        XCTAssertEqual(layout.count, 3)
        XCTAssertEqual(layout[0].y + layout[0].height, 158, accuracy: 1e-4)
        XCTAssertEqual(layout[2].y, 155, accuracy: 1e-4)
        XCTAssertEqual(layout[0].y - (layout[1].y + layout[1].height), 0, accuracy: 1e-4)
        XCTAssertEqual(layout[1].y - (layout[2].y + layout[2].height), 0, accuracy: 1e-4)

        let roomy = DailyTimelineChart.segmentLayout(
            values: [1.3, 1.3, 1.4], scale: 100, plotHeight: 100, plotMaxY: 158)
        // Total height is 4pt: 3x 1pt segments + 2x 0.5pt uniform gaps.
        XCTAssertEqual(roomy[0].y - (roomy[1].y + roomy[1].height), 0.5, accuracy: 1e-4)
        XCTAssertEqual(roomy[1].y - (roomy[2].y + roomy[2].height), 0.5, accuracy: 1e-4)
        XCTAssertEqual(roomy[2].y, 154, accuracy: 1e-4)
    }
}

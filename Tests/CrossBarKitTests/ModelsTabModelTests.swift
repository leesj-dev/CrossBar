import AppKit
import CrossBarUsage
import SwiftUI
import XCTest
@testable import CrossBarKit

final class ModelsTabModelTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!
    private let today = CrossBarUsage.UsageDay(rawValue: "2026-11-11")!

    private func row(_ model: String, _ day: String, input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0, requests: Int = 1) -> UsageRow {
        let d = CrossBarUsage.UsageDay(rawValue: day)!
        let hour = ISO8601DateFormatter().date(from: day + "T10:00:00Z")!
        return UsageRow(
            harness: .claude, model: model, hourStart: hour, date: d, requests: requests,
            tokens: TokenCounts(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite)).priced()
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
        XCTAssertEqual(m.dailyAverage, 10)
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
        XCTAssertEqual(ModelsMetric.allCases, [.total, .requests, .cost])
        let r = [row("gpt-5.5", "2026-11-11", input: 1, output: 2, cacheRead: 3, cacheWrite: 4, requests: 9)]
        XCTAssertEqual(make(r, metric: .requests).total, 9)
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

    func test_hslConversion() {
        let red = ModelIdentity.rgb(hue: 0, saturation: 100, lightness: 50)
        XCTAssertEqual(red.red, 1, accuracy: 1 / 255)
        XCTAssertEqual(red.green, 0, accuracy: 1 / 255)
        XCTAssertEqual(red.blue, 0, accuracy: 1 / 255)
        // hsl(215, 70%, 83%): q = 0.83 + 0.7 - 0.581 = 0.949, p = 0.711; hue 215/360 = 0.5972
        // r = p (t = 0.9306) = 0.711, g = p + (q-p)*(2/3-0.5972)*6 = 0.8102 (checked with colorsys), b = q = 0.949
        let blue = ModelIdentity.rgb(hue: 215, saturation: 70, lightness: 83)
        XCTAssertEqual(blue.red, 0.711, accuracy: 1 / 255)
        XCTAssertEqual(blue.green, 0.8102, accuracy: 1 / 255)
        XCTAssertEqual(blue.blue, 0.949, accuracy: 1 / 255)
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

    // MARK: - Fix round 1

    func test_rangeStartsAreAssertedDirectly() {
        XCTAssertEqual(make([], range: .days7).start.rawValue, "2026-11-05")
        XCTAssertEqual(make([], range: .days30).start.rawValue, "2026-10-13")
        XCTAssertEqual(make([], range: .days90).start.rawValue, "2026-08-14")
        XCTAssertEqual(make([], range: .days90).days.count, 90)
    }

    func test_allTimeWithOnlyFutureRowsStartsToday() {
        let m = make([row("gpt-5.5", "2026-12-01", input: 5)], range: .all)
        XCTAssertEqual(m.start, today)
        XCTAssertTrue(m.models.isEmpty)
        let future = make([row("gpt-5.5", "2026-11-12", input: 5), row("gpt-5.5", "2026-11-11", input: 2)])
        XCTAssertEqual(future.total, 2)
    }

    func test_sameModelSameDayRowsAreSummed() {
        let m = make([row("gpt-5.5", "2026-11-11", input: 4), row("gpt-5.5", "2026-11-11", input: 6)])
        XCTAssertEqual(m.days.last?.values["gpt-5.5"], 10)
        XCTAssertEqual(m.models[0].value, 10)
    }

    func test_zeroValueDayOmitsTheKey() {
        let m = make([row("gpt-5.5", "2026-11-10", input: 3), row("claude-opus-5-5", "2026-11-11", input: 1)])
        XCTAssertEqual(m.days[5].values, ["gpt-5.5": 3])
        XCTAssertEqual(m.days[6].values, ["claude-opus-5.5": 1])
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

    func test_settingKeysArePinned() {
        XCTAssertEqual(ModelsSetting.metricKey, "crossbar.models.metric")
        XCTAssertEqual(ModelsSetting.rangeKey, "crossbar.models.range")
        XCTAssertEqual(ModelsSetting.hiddenKey, "crossbar.models.hidden")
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

    func test_dateTickIndices() {
        XCTAssertEqual(ModelsAxis.dateTickIndices(dayCount: 0), [])
        XCTAssertEqual(ModelsAxis.dateTickIndices(dayCount: 1), [0])
        XCTAssertEqual(ModelsAxis.dateTickIndices(dayCount: 3), [0, 1, 2])
        XCTAssertEqual(ModelsAxis.dateTickIndices(dayCount: 5), [0, 1, 2, 3, 4])
        XCTAssertEqual(ModelsAxis.dateTickIndices(dayCount: 30), [0, 7, 15, 22, 29])
    }

    func test_dateTicksAreVisuallyEvenlySpaced() {
        XCTAssertEqual(
            ModelsAxis.dateTicks(dayCount: 0, plotMinX: 20, plotWidth: 300, firstLabelWidth: 26, lastLabelWidth: 26),
            [])
        XCTAssertEqual(
            ModelsAxis.dateTicks(dayCount: 1, plotMinX: 20, plotWidth: 300, firstLabelWidth: 26, lastLabelWidth: 26),
            [ModelsAxis.DateTick(dayIndex: 0, x: 170, anchor: .center)])

        for dayCount in [5, 7, 30, 90] {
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

    @MainActor
    func test_tooltipLayoutPlacesTooltipBesideAnchor() {
        func measureOrigin(anchor: CGPoint) -> CGPoint? {
            var measured: CGPoint?
            let view = Color.clear
                .frame(width: 340, height: 150)
                .overlay {
                    ChartTooltipLayout(anchor: anchor) {
                        Color.clear
                            .frame(width: 120, height: 80)
                            .background(
                                GeometryReader { geo in
                                    Color.clear.onAppear {
                                        measured = geo.frame(in: .named("chart")).origin
                                    }
                                }
                            )
                    }
                }
                .coordinateSpace(name: "chart")
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 340, height: 150)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            return measured
        }

        XCTAssertEqual(measureOrigin(anchor: CGPoint(x: 50, y: 20)), CGPoint(x: 62, y: 20))
        XCTAssertEqual(measureOrigin(anchor: CGPoint(x: 300, y: 20)), CGPoint(x: 168, y: 20))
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
            hourRow("gpt-5.5", "2026-11-11T14:00:00Z", day: "2026-11-11", zone: utc, input: 100),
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

    func test_hourlyTotalsMatchTheDailyBarForThatDay() {
        let rows = (0..<24).map { h in
            hourRow("gpt-5.5", String(format: "2026-11-10T%02d:30:00Z", h), day: "2026-11-10", zone: utc, input: h + 1)
        }
        let daily = make(rows)
        let hours = hourly(rows, day: "2026-11-10", zone: utc)
        let dayBar = daily.days.first { $0.date.rawValue == "2026-11-10" }!
        XCTAssertEqual(hours.total, dayBar.values["gpt-5.5"])
        XCTAssertEqual(hours.days.reduce(0) { $0 + ($1.values["gpt-5.5"] ?? 0) }, dayBar.values["gpt-5.5"])
    }

    func test_hourlyHiddenModelsAndUnpricedCostFollowTheDailyRules() {
        let rows = [
            hourRow("gpt-5.5", "2026-11-10T09:00:00Z", day: "2026-11-10", zone: utc, input: 10),
            hourRow("not-a-model", "2026-11-10T09:10:00Z", day: "2026-11-10", zone: utc, input: 10, requests: 2),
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
            hourRow("gpt-5.5", "2026-03-08T07:30:00Z", day: "2026-03-08", zone: ny, input: 2), // 03:30 EDT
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
            hourRow("gpt-5.5", "2026-11-01T07:30:00Z", day: "2026-11-01", zone: ny, input: 4), // 02:30 EST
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
}

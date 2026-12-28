import CrossBarUsage
import Foundation
import SwiftUI

enum ModelsMetric: String, CaseIterable, Identifiable {
    case total, requests, sessions, cost

    var id: String { rawValue }

    var title: String {
        switch self {
        case .total: "Total tokens"
        case .requests: "Requests / calls"
        case .sessions: "Sessions"
        case .cost: "Estimated cost"
        }
    }

    /// Counts and tokens are whole numbers, so their axis never shows fractional ticks.
    var isInteger: Bool { self != .cost }

    /// Axis labels, chart tooltips and list values: tokens and counts abbreviate, cost keeps cents.
    func format(_ value: Double, compact: Bool = true) -> String {
        switch self {
        case .cost: ModelsFormat.cost(value)
        default: MetricFormatter.number(value, kind: .count, style: compact ? .row : .full)
        }
    }
}

enum ModelsRange: String, CaseIterable, Identifiable {
    case hours24, days7, days30, days90, all

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hours24: "Last 24h"
        case .days7: "7 days"
        case .days30: "30 days"
        case .days90: "90 days"
        case .all: "All time"
        }
    }

    var shortTitle: String {
        switch self {
        case .hours24: "24h"
        case .days7: "7d"
        case .days30: "30d"
        case .days90: "90d"
        case .all: "All"
        }
    }
}

enum ModelsFormat {
    /// `$1,234.56`; a positive amount under a cent is `<$0.01`.
    static func cost(_ value: Double) -> String {
        if value > 0, value < 0.01 { return "<$0.01" }
        return MetricFormatter.number(value, kind: .dollars, style: .full)
    }
}

/// The Models tab's persisted choices. Unknown stored values fall back to the defaults.
enum ModelsSetting {
    static let metricKey = "crossbar.models.metric"
    static let rangeKey = "crossbar.models.range"
    static let hiddenKey = "crossbar.models.hidden"
    static let showExactTotalKey = "crossbar.models.showExactTotal"

    static func metric(_ raw: String?) -> ModelsMetric { raw.flatMap(ModelsMetric.init(rawValue:)) ?? .total }
    static func range(_ raw: String?) -> ModelsRange { raw.flatMap(ModelsRange.init(rawValue:)) ?? .days30 }

    static func hidden(_ defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.stringArray(forKey: hiddenKey) ?? [])
    }

    static func saveHidden(_ hidden: Set<String>, to defaults: UserDefaults = .standard) {
        defaults.set(hidden.sorted(), forKey: hiddenKey)
    }
}

struct ModelsTabModel: Equatable {
    struct ModelTotal: Equatable {
        let modelID: String
        let value: Double
        let unpricedRequests: Int
    }

    struct Day: Equatable {
        let date: CrossBarUsage.UsageDay
        let values: [String: Double]
        /// Cost metric only: requests with no published price on this day, hidden models excluded.
        var unpricedRequests = 0
        /// The local clock hour (0–23) in an hourly model; nil in a daily one.
        var hour: Int?
        /// Sessions metric only: distinct session keys for visible models in this bin and per model.
        var sessionKeys: Set<String> = []
        var modelSessionKeys: [String: Set<String>] = [:]
    }

    let start: CrossBarUsage.UsageDay
    let end: CrossBarUsage.UsageDay
    let models: [ModelTotal]
    let modelColors: [String: Color]
    func color(forID id: String) -> Color { modelColors[id] ?? ModelIdentity.color(forID: id) }
    /// One entry per day, or per clock hour (24) of `focusDay` in an hourly model.
    let days: [Day]
    /// The day shown by hour, or nil for the daily view of the range.
    let focusDay: CrossBarUsage.UsageDay?
    let total: Double
    /// Per day, or per hour in an hourly model.
    let average: Double
    var isHourly: Bool { focusDay != nil || isRolling24h }
    let isRolling24h: Bool
    /// When viewing a focused day, the p95 hourly bar height across the active range.
    let focusBaseValue: Double?
    /// Cost metric only: unpriced requests of the visible models.
    let visibleUnpricedRequests: Int

    /// The cost metric with records but no price for any visible one: the total is unknown, not zero.
    var costUnavailable: Bool { visibleUnpricedRequests > 0 && total == 0 }

    init(
        report: UsageReport, metric: ModelsMetric, range: ModelsRange,
        hiddenModels: Set<String>, today: CrossBarUsage.UsageDay,
        focusDay: CrossBarUsage.UsageDay? = nil, timeZone: TimeZone = .current,
        now: Date = Date()
    ) {
        // Normalizing a name runs several regular expressions, so each distinct raw name is normalized once.
        var ids: [String: String] = [:]
        func modelID(_ raw: String) -> String {
            if let id = ids[raw] { return id }
            let id = ModelIdentity.id(raw)
            ids[raw] = id
            return id
        }

        let rolling24h = focusDay == nil && range == .hours24
        isRolling24h = rolling24h
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone

        let endHour = calendar.dateInterval(of: .hour, for: now)?.start ?? now
        let startHour = calendar.date(byAdding: .hour, value: -23, to: endHour) ?? endHour

        let start: CrossBarUsage.UsageDay
        switch range {
        case .hours24: start = CrossBarUsage.UsageDay(date: startHour, timeZone: timeZone)
        case .days7: start = today.adding(days: -6)
        case .days30: start = today.adding(days: -29)
        case .days90: start = today.adding(days: -89)
        case .all:
            let first = report.rows.lazy.filter { modelID($0.model) != ModelIdentity.autoReviewID }.map(\.date).min()
            start = first.map { min($0, today) } ?? today
        }
        self.focusDay = focusDay
        let first = focusDay ?? start
        let last = focusDay ?? today
        self.start = first
        end = last
        // Day arithmetic goes through Calendar, so each distinct day's index is computed once.
        var dayIndices: [CrossBarUsage.UsageDay: Int] = [:]
        func bin(_ row: UsageRow) -> Int {
            if rolling24h {
                let h = calendar.dateComponents([.hour], from: startHour, to: row.hourStart).hour ?? 0
                return max(0, min(23, h))
            }
            if focusDay != nil { return calendar.component(.hour, from: row.hourStart) }
            if let index = dayIndices[row.date] { return index }
            let index = first.distance(to: row.date)
            dayIndices[row.date] = index
            return index
        }

        var totals: [String: (value: Double, unpriced: Int)] = [:]
        var sessionTotals: [String: Set<String>] = [:]
        var visibleSessionKeys: Set<String> = []
        var perBin: [Int: [String: Double]] = [:]
        var perBinSessions: [Int: Set<String>] = [:]
        var perBinModelSessions: [Int: [String: Set<String>]] = [:]
        var unpricedPerBin: [Int: Int] = [:]
        for row in report.rows {
            if rolling24h {
                guard row.hourStart >= startHour, row.hourStart <= endHour else { continue }
            } else {
                guard row.date >= first, row.date <= last else { continue }
            }
            let id = modelID(row.model)
            if id == ModelIdentity.autoReviewID { continue }
            if metric == .sessions {
                sessionTotals[id, default: []].formUnion(row.sessionKeys)
                if !hiddenModels.contains(id), !row.sessionKeys.isEmpty {
                    visibleSessionKeys.formUnion(row.sessionKeys)
                    let index = bin(row)
                    perBinSessions[index, default: []].formUnion(row.sessionKeys)
                    perBinModelSessions[index, default: [:]][id, default: []].formUnion(row.sessionKeys)
                }
                continue
            }
            let value: Double
            var unpriced = 0
            switch metric {
            case .total: value = Double(row.tokens.total)
            case .requests: value = Double(row.requests)
            case .sessions: continue
            case .cost:
                value = row.cost
                unpriced = row.unpricedRequests
            }
            var entry = totals[id] ?? (0, 0)
            entry.value += value
            entry.unpriced += unpriced
            totals[id] = entry
            if !hiddenModels.contains(id) {
                let index = bin(row)
                if value != 0 { perBin[index, default: [:]][id, default: 0] += value }
                if unpriced > 0 { unpricedPerBin[index, default: 0] += unpriced }
            }
        }
        if metric == .sessions {
            totals = sessionTotals.mapValues { (Double($0.count), 0) }
            for (index, byModel) in perBinModelSessions {
                let counts = byModel.compactMapValues { $0.isEmpty ? nil : Double($0.count) }
                if !counts.isEmpty { perBin[index] = counts }
            }
        }

        models = totals
            .map { ModelTotal(modelID: $0.key, value: $0.value.value, unpricedRequests: $0.value.unpriced) }
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.modelID < $1.modelID }
        modelColors = ModelIdentity.oklchMap(forIDs: models.map(\.modelID)).mapValues { oklch in
            let c = ModelIdentity.rgb(oklch: oklch)
            return Color(red: c.red, green: c.green, blue: c.blue)
        }
        let count = (focusDay != nil || rolling24h) ? 24 : max(0, first.distance(to: last)) + 1
        days = (0..<count).map { index in
            if rolling24h {
                let hourDate = calendar.date(byAdding: .hour, value: index, to: startHour) ?? startHour
                let day = CrossBarUsage.UsageDay(date: hourDate, timeZone: timeZone)
                let h = calendar.component(.hour, from: hourDate)
                return Day(
                    date: day, values: perBin[index] ?? [:],
                    unpricedRequests: unpricedPerBin[index] ?? 0, hour: h,
                    sessionKeys: perBinSessions[index] ?? [],
                    modelSessionKeys: perBinModelSessions[index] ?? [:])
            }
            return Day(
                date: focusDay ?? first.adding(days: index), values: perBin[index] ?? [:],
                unpricedRequests: unpricedPerBin[index] ?? 0, hour: focusDay == nil ? nil : index,
                sessionKeys: perBinSessions[index] ?? [],
                modelSessionKeys: perBinModelSessions[index] ?? [:])
        }
        let visibleTotal = models.filter { !hiddenModels.contains($0.modelID) }.reduce(0) { $0 + $1.value }
        total = metric == .sessions ? Double(visibleSessionKeys.count) : visibleTotal
        let averageNumerator = metric == .sessions
            ? Double(days.reduce(0) { $0 + $1.sessionKeys.count })
            : visibleTotal
        average = averageNumerator / Double(count)
        visibleUnpricedRequests = models.filter { !hiddenModels.contains($0.modelID) }.reduce(0) { $0 + $1.unpricedRequests }

        focusBaseValue = focusDay == nil ? nil : Self.focusBaseValue(
            rows: report.rows.filter {
                guard $0.date >= start, $0.date <= today else { return false }
                let id = modelID($0.model)
                return id != ModelIdentity.autoReviewID && !hiddenModels.contains(id)
            },
            metric: metric, calendar: calendar)
    }

    /// The p95 of the hourly totals of `rows`, over every day they cover.
    private static func focusBaseValue(rows: [UsageRow], metric: ModelsMetric, calendar: Calendar) -> Double? {
        struct DayHour: Hashable {
            let date: CrossBarUsage.UsageDay
            let hour: Int
        }
        var totals: [DayHour: Double] = [:]
        var sessions: [DayHour: Set<String>] = [:]
        for row in rows {
            let key = DayHour(date: row.date, hour: calendar.component(.hour, from: row.hourStart))
            switch metric {
            case .total: totals[key, default: 0] += Double(row.tokens.total)
            case .requests: totals[key, default: 0] += Double(row.requests)
            case .cost: totals[key, default: 0] += row.cost
            case .sessions: sessions[key, default: []].formUnion(row.sessionKeys)
            }
        }
        if metric == .sessions { totals = sessions.mapValues { Double($0.count) } }
        return percentile(Array(totals.values), p: 0.95)
    }

    static func percentile(_ values: [Double], p: Double) -> Double? {
        let positive = values.filter { $0 > 0 }.sorted()
        guard !positive.isEmpty else { return nil }
        if positive.count == 1 { return positive[0] }
        let clamped = max(0, min(1, p))
        let idx = clamped * Double(positive.count - 1)
        let lo = Int(floor(idx))
        let hi = Int(ceil(idx))
        let t = idx - Double(lo)
        return positive[lo] + t * (positive[hi] - positive[lo])
    }

    static func focusAxisTarget(dayMax: Double, baseTop: Double?, lowRatio: Double = 0.2) -> Double {
        guard let baseTop, baseTop > 0 else { return dayMax }
        if dayMax > baseTop { return dayMax }
        let floor = baseTop * lowRatio
        if dayMax > 0, dayMax <= floor { return floor }
        return baseTop
    }

    /// Half-open index ranges that cover `dayCount` days in at most `maxBuckets` groups of adjacent
    /// days, so every drawn bar keeps a visible width.
    /// The day index under a pointer at `fraction` (0...1) of the plot's width. Bars may group adjacent days,
    /// but a click picks the single day under the pointer, so it never depends on the bucketing.
    static func dayIndex(atFraction fraction: Double, dayCount: Int) -> Int? {
        guard dayCount > 0, fraction.isFinite, fraction >= 0, fraction <= 1 else { return nil }
        return min(dayCount - 1, Int(floor(fraction * Double(dayCount))))
    }

    static func buckets(dayCount: Int, maxBuckets: Int) -> [Range<Int>] {
        guard dayCount > 0, maxBuckets > 0 else { return [] }
        if dayCount <= maxBuckets { return (0..<dayCount).map { $0..<($0 + 1) } }
        return (0..<maxBuckets).map { i in
            (i * dayCount / maxBuckets)..<((i + 1) * dayCount / maxBuckets)
        }
    }
}

extension ModelIdentity {
    /// Converts `oklch(l, c, h)` to gamut-mapped sRGB components in 0...1.
    static func rgb(oklch: OklchColor) -> (red: Double, green: Double, blue: Double) {
        let rad = Double(oklch.h) * .pi / 180
        let cosH = cos(rad)
        let sinH = sin(rad)
        func linearRGB(chroma: Double) -> (Double, Double, Double) {
            let a = chroma * cosH
            let b = chroma * sinH
            let l_ = oklch.l + 0.3963377774 * a + 0.2158037573 * b
            let m_ = oklch.l - 0.1055613458 * a - 0.0638541728 * b
            let s_ = oklch.l - 0.0894841775 * a - 1.2914855480 * b
            let l = l_ * l_ * l_
            let m = m_ * m_ * m_
            let s = s_ * s_ * s_
            return (
                +4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
                -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
                -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s
            )
        }
        func inGamut(_ rgb: (Double, Double, Double)) -> Bool {
            rgb.0 >= 0 && rgb.0 <= 1 && rgb.1 >= 0 && rgb.1 <= 1 && rgb.2 >= 0 && rgb.2 <= 1
        }
        var picked = linearRGB(chroma: oklch.c)
        if !inGamut(picked) {
            var low = 0.0
            var high = oklch.c
            for _ in 0..<12 {
                let mid = (low + high) / 2
                if inGamut(linearRGB(chroma: mid)) { low = mid } else { high = mid }
            }
            picked = linearRGB(chroma: low)
        }
        func compand(_ v: Double) -> Double {
            let clamped = max(0, min(1, v))
            return clamped <= 0.0031308 ? 12.92 * clamped : 1.055 * pow(clamped, 1 / 2.4) - 0.055
        }
        return (compand(picked.0), compand(picked.1), compand(picked.2))
    }

    static func color(forID id: String) -> Color {
        let c = rgb(oklch: oklch(id))
        return Color(red: c.red, green: c.green, blue: c.blue)
    }
}

enum ModelsAxis {
    struct Tick: Equatable {
        let value: Double
        let label: String
    }

    /// Evenly spaced round ticks from 0 to the tightest round ceiling at or above `maximum`,
    /// at most `maxIntervals` steps of clean multiples of a power of ten; whole steps for integer
    /// metrics and at least a cent for cost. The last tick is the top of the chart.
    static func ticks(maximum: Double, metric: ModelsMetric, maxIntervals: Int = 5) -> [Tick] {
        guard maximum > 0, maximum.isFinite else { return [Tick(value: 0, label: label(0, metric))] }
        let step = step(for: maximum, unit: metric.isInteger ? 1 : 0.01, maxIntervals: maxIntervals)
        let count = max(1, Int((maximum / step - 1e-9).rounded(.up)))
        var seen = Set<String>()
        return (0...count).compactMap { index in
            let value = Double(index) * step
            let text = label(value, metric)
            return seen.insert(text).inserted ? Tick(value: value, label: text) : nil
        }
    }

    struct DateTick: Equatable {
        let dayIndex: Int
        let x: Double
        let anchor: UnitPoint
    }

    /// Minimum space between two neighboring date labels when every day has one.
    static let minDateLabelGap: Double = 6

    /// X-axis date ticks. When every day's label fits its column, each day gets one centered under its bar.
    /// Otherwise `targetCount` labels sit at visually equal center-to-center spacing across the plot width,
    /// with the first and last labels pinned to `plotMinX` and `plotMinX + plotWidth`.
    static func dateTicks(
        dayCount: Int,
        plotMinX: Double,
        plotWidth: Double,
        firstLabelWidth: Double,
        lastLabelWidth: Double,
        targetCount: Int = 5
    ) -> [DateTick] {
        guard dayCount > 0, targetCount > 0 else { return [] }
        let column = plotWidth / Double(dayCount)
        if column >= max(firstLabelWidth, lastLabelWidth) + minDateLabelGap {
            return (0..<dayCount).map { day in
                DateTick(dayIndex: day, x: plotMinX + (Double(day) + 0.5) * column, anchor: .center)
            }
        }
        let count = min(dayCount, targetCount)
        if count == 1 {
            return [DateTick(dayIndex: 0, x: plotMinX + plotWidth / 2, anchor: .center)]
        }
        let plotMaxX = plotMinX + plotWidth
        let firstCenter = plotMinX + firstLabelWidth / 2
        let lastCenter = plotMaxX - lastLabelWidth / 2
        let span = lastCenter - firstCenter
        let last = dayCount - 1
        return (0..<count).map { i in
            if i == 0 {
                return DateTick(dayIndex: 0, x: plotMinX, anchor: .leading)
            }
            if i == count - 1 {
                return DateTick(dayIndex: last, x: plotMaxX, anchor: .trailing)
            }
            let t = Double(i) / Double(count - 1)
            let x = firstCenter + t * span
            let dayIndex: Int
            if dayCount <= count {
                dayIndex = i
            } else {
                let fraction = plotWidth > 0 ? min(1, max(0, (x - plotMinX) / plotWidth)) : t
                dayIndex = ModelsTabModel.dayIndex(atFraction: fraction, dayCount: dayCount) ?? i
            }
            return DateTick(dayIndex: dayIndex, x: x, anchor: .center)
        }
    }

    /// Clean step multipliers paired with a tie-breaking cleanliness rank (lower is cleaner).
    private static let stepCandidates: [(multiplier: Double, rank: Int)] = [
        (1, 0), (1.5, 7), (2, 2), (2.5, 3), (3, 5), (4, 4), (5, 1), (6, 6), (8, 8), (10, 0), (15, 7)
    ]

    /// The round step (a whole number of `unit`s) that covers `maximum` in at most `maxIntervals`
    /// steps with at least 4 intervals when possible and the smallest ceiling above `maximum`,
    /// breaking ties toward cleaner step multiples.
    static func step(for maximum: Double, unit: Double, maxIntervals: Int) -> Double {
        let magnitude = pow(10, log10(maximum / Double(maxIntervals)).rounded(.down))
        struct Choice {
            let step: Double, top: Double
            let tooFew: Int, rank: Int, count: Int
        }
        var best: Choice?
        for candidate in stepCandidates {
            let step = max(unit, candidate.multiplier * magnitude)
            let units = step / unit
            if abs(units - units.rounded()) > 1e-6 { continue }
            let count = max(1, Int((maximum / step - 1e-9).rounded(.up)))
            if count > maxIntervals { continue }
            let top = Double(count) * step
            let tooFew = count >= 4 ? 0 : 4 - count
            let isBetter: Bool = if let current = best {
                if tooFew != current.tooFew {
                    tooFew < current.tooFew
                } else if abs(top - current.top) > 1e-9 {
                    top < current.top
                } else {
                    (candidate.rank, count) < (current.rank, current.count)
                }
            } else {
                true
            }
            if isBetter {
                best = Choice(step: step, top: top, tooFew: tooFew, rank: candidate.rank, count: count)
            }
        }
        return best?.step ?? max(unit, 10 * magnitude)
    }

    /// Short enough for the chart's left inset: `$12.3K`, `$950`, `$0.50`, `1.5M`, `800`.
    static func label(_ value: Double, _ metric: ModelsMetric) -> String {
        switch metric {
        case .cost:
            if value >= 1000 {
                return "$" + value.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)).locale(Locale(identifier: "en_US")))
            }
            let whole = value >= 100 || (value * 100).rounded() == value.rounded() * 100
            return "$" + value.formatted(.number.precision(.fractionLength(whole ? 0 : 2)).locale(Locale(identifier: "en_US")))
        default:
            let rounded = value.rounded()
            if abs(rounded) >= 1000 {
                return MetricFormatter.compactCount(rounded, trimTrailingZeros: true)
            }
            return MetricFormatter.number(rounded, kind: .count, style: .row)
        }
    }
}

enum ChartTooltipPlacement {
    /// Top-left of a tooltip for a pointer at `anchor`: right of the pointer over the left half of the
    /// container and left of it over the right half, then clamped 8pt inside the container on both axes.
    /// The side depends on the pointer alone, so tooltips of different widths never flip it back and forth.
    static func origin(anchor: CGPoint, size: CGSize, container: CGSize) -> CGPoint {
        var x = anchor.x <= container.width / 2 ? anchor.x + 12 : anchor.x - 12 - size.width
        x = max(8, min(container.width - 8 - size.width, x))
        let y = max(8, min(container.height - 8 - size.height, anchor.y))
        return CGPoint(x: x, y: y)
    }
}

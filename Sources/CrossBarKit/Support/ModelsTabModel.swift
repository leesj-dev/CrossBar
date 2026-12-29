import CrossBarAccounts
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
}

enum ModelsFormat {
    /// `$1,234.56`; a positive amount under a cent is `<$0.01`.
    static func cost(_ value: Double) -> String {
        if value > 0, value < 0.01 { return "<$0.01" }
        return MetricFormatter.number(value, kind: .dollars, style: .full)
    }
}

/// The models that the app's figures count, by the names the engine gives them.
struct ShownModels {
    /// Normalizing a name runs several regular expressions, so each distinct name is normalized once.
    private var ids: [String: String] = [:]

    /// Nil for Codex's automatic-review model, which the figures leave out.
    mutating func id(_ name: String) -> String? {
        let id = ids[name] ?? ModelIdentity.id(name)
        ids[name] = id
        return id == ModelIdentity.autoReviewID ? nil : id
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
        var shownModels = ShownModels()
        func modelID(_ raw: String) -> String? { shownModels.id(raw) }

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
            let first = report.rows.lazy.filter { modelID($0.model) != nil }.map(\.date).min()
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
            guard let id = modelID(row.model) else { continue }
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
                return modelID($0.model).map { !hiddenModels.contains($0) } ?? false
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

    /// The day index under a pointer at `fraction` (0...1) of the plot's width. Bars may group adjacent days,
    /// but a click picks the single day under the pointer, so it never depends on the bucketing.
    static func dayIndex(atFraction fraction: Double, dayCount: Int) -> Int? {
        guard dayCount > 0, fraction.isFinite, fraction >= 0, fraction <= 1 else { return nil }
        return min(dayCount - 1, Int(floor(fraction * Double(dayCount))))
    }

    /// Half-open index ranges that cover `dayCount` days in at most `maxBuckets` groups of adjacent
    /// days, so every drawn bar keeps a visible width.
    static func buckets(dayCount: Int, maxBuckets: Int) -> [Range<Int>] {
        guard dayCount > 0, maxBuckets > 0 else { return [] }
        if dayCount <= maxBuckets { return (0..<dayCount).map { $0..<($0 + 1) } }
        return (0..<maxBuckets).map { i in
            (i * dayCount / maxBuckets)..<((i + 1) * dayCount / maxBuckets)
        }
    }
}

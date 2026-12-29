import CrossBarAccounts
import SwiftUI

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

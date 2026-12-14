import AppKit
import CrossBarUsage
import SwiftUI

/// Stacked daily bars for the Models tab. Ported from Chronicles' `DailyTimelineView`: the Canvas
/// drawing (gridlines, bars, ticks) and the pointer-to-day math, resized for the 340pt panel.
/// Days beyond the available width are drawn as buckets of adjacent days; the model stays per-day.
/// An hourly model (`model.isHourly`) draws its 24 clock hours with the same rules.
struct DailyTimelineChart: View {
    let model: ModelsTabModel
    let metric: ModelsMetric
    let summary: String
    /// Called with the index of the day under a click. Nil makes the chart read-only (the hourly view).
    var onSelectDay: ((Int) -> Void)? = nil

    static let height: CGFloat = 176
    private static let tickGap: CGFloat = 5
    private static let minPlotLeft: CGFloat = 18
    private static let plotRight: CGFloat = 4
    private static let plotTop: CGFloat = 6
    private static let plotBottom: CGFloat = 18

    @State private var hoverBucket: Int?
    @State private var pointer: CGPoint = .zero

    /// One drawn bar: the day indices it covers and its stacked values in model order.
    struct Bucket: Equatable {
        let days: Range<Int>
        let segments: [(modelID: String, value: Double)]
        /// Sessions metric only: distinct sessions across visible models in `days`.
        var distinctTotal: Double? = nil
        var stackTotal: Double { segments.reduce(0) { $0 + $1.value } }
        var total: Double { distinctTotal ?? stackTotal }
        static func == (l: Bucket, r: Bucket) -> Bool {
            l.days == r.days && l.distinctTotal == r.distinctTotal
                && l.segments.map(\.modelID) == r.segments.map(\.modelID)
                && l.segments.map(\.value) == r.segments.map(\.value)
        }
    }

    private static func plotLeft(for ticks: [ModelsAxis.Tick]) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 9)
        let maxWidth = ticks.map { ceil(($0.label as NSString).size(withAttributes: [.font: font]).width) }.max() ?? 0
        return max(minPlotLeft, maxWidth + tickGap)
    }

    private func buckets(width: CGFloat, plotLeft: CGFloat) -> [Bucket] {
        let plotWidth = max(1, width - plotLeft - Self.plotRight)
        let ranges = ModelsTabModel.buckets(dayCount: model.days.count, maxBuckets: max(1, Int(plotWidth)))
        let order = model.models.map(\.modelID)
        return ranges.map { range in
            if metric == .sessions {
                if range.count == 1 {
                    let day = model.days[range.lowerBound]
                    return Bucket(
                        days: range,
                        segments: order.compactMap { id in day.values[id].map { (id, $0) } },
                        distinctTotal: Double(day.sessionKeys.count))
                }
                var modelSessions: [String: Set<String>] = [:]
                var distinct: Set<String> = []
                for index in range {
                    let day = model.days[index]
                    distinct.formUnion(day.sessionKeys)
                    for (id, keys) in day.modelSessionKeys { modelSessions[id, default: []].formUnion(keys) }
                }
                return Bucket(
                    days: range,
                    segments: order.compactMap { id in
                        guard let count = modelSessions[id]?.count, count > 0 else { return nil }
                        return (id, Double(count))
                    },
                    distinctTotal: Double(distinct.count))
            }
            var sums: [String: Double] = [:]
            for index in range { for (id, v) in model.days[index].values { sums[id, default: 0] += v } }
            return Bucket(days: range, segments: order.compactMap { id in sums[id].map { (id, $0) } })
        }
    }

    var body: some View {
        GeometryReader { geo in
            let baseTop = model.focusBaseValue.flatMap { ModelsAxis.ticks(maximum: $0, metric: metric).last?.value }
            let seedBars = buckets(width: geo.size.width, plotLeft: Self.minPlotLeft)
            let seedRaw = max(seedBars.map(\.stackTotal).max() ?? 0, 0)
            let seedMax = ModelsTabModel.focusAxisTarget(dayMax: seedRaw, baseTop: baseTop, lowRatio: 0.2)
            let ticks = ModelsAxis.ticks(maximum: seedMax, metric: metric)
            let plotLeft = Self.plotLeft(for: ticks)
            let finalPlotWidth = max(1, geo.size.width - plotLeft - Self.plotRight)
            let bars = plotLeft == Self.minPlotLeft || model.days.count <= Int(finalPlotWidth)
                ? seedBars
                : buckets(width: geo.size.width, plotLeft: plotLeft)
            let rawMax = max(bars.map(\.stackTotal).max() ?? 0, 0)
            let maximum = ModelsTabModel.focusAxisTarget(dayMax: rawMax, baseTop: baseTop, lowRatio: 0.2)
            let finalTicks = maximum == seedMax ? ticks : ModelsAxis.ticks(maximum: maximum, metric: metric)
            ZStack(alignment: .topLeading) {
                Canvas { context, size in draw(context, size, bars, finalTicks, plotLeft: plotLeft, highlighted: onSelectDay == nil ? nil : hoverBucket) }
                    .accessibilityHidden(true)
                    // An overlay never sizes the chart, and the custom layout places the tooltip from its
                    // own measured size in the same layout pass without alignment-guide quirks or 1-frame lag.
                    .overlay {
                        ChartTooltipLayout(anchor: pointer) {
                            if let index = hoverBucket, bars.indices.contains(index) {
                                tooltip(bars[index], maxWidth: geo.size.width - 16)
                                    .fixedSize()
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                        .allowsHitTesting(false)
                    }
                Color.clear.contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let point):
                            pointer = point
                            hoverBucket = bucketIndex(at: point, size: geo.size, plotLeft: plotLeft, count: bars.count)
                        case .ended:
                            hoverBucket = nil
                        }
                    }
                    .pointerStyle(onSelectDay != nil && hoverBucket != nil ? .link : nil)
                    .gesture(SpatialTapGesture().onEnded { tap in
                        guard let onSelectDay, let index = dayIndex(at: tap.location, size: geo.size, plotLeft: plotLeft) else { return }
                        hoverBucket = nil
                        onSelectDay(index)
                    }, isEnabled: onSelectDay != nil)
            }
            .onChange(of: model) { hoverBucket = nil }
        }
        .frame(height: Self.height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(summary)
    }

    /// The day under a click: the single day at the pointer, also when bars group several days.
    private func dayIndex(at point: CGPoint, size: CGSize, plotLeft: CGFloat) -> Int? {
        let plot = plot(size, plotLeft: plotLeft)
        guard point.y >= plot.minY, point.y <= plot.maxY else { return nil }
        return ModelsTabModel.dayIndex(atFraction: (point.x - plot.minX) / plot.width, dayCount: model.days.count)
    }

    private func plot(_ size: CGSize, plotLeft: CGFloat) -> CGRect {
        CGRect(
            x: plotLeft, y: Self.plotTop,
            width: max(1, size.width - plotLeft - Self.plotRight),
            height: max(1, size.height - Self.plotTop - Self.plotBottom))
    }

    private func bucketIndex(at point: CGPoint, size: CGSize, plotLeft: CGFloat, count: Int) -> Int? {
        let plot = plot(size, plotLeft: plotLeft)
        guard count > 0, point.y >= plot.minY, point.y <= plot.maxY else { return nil }
        let fraction = (point.x - plot.minX) / plot.width
        guard fraction >= 0, fraction <= 1 else { return nil }
        return min(count - 1, Int(floor(fraction * Double(count))))
    }

    private func draw(_ context: GraphicsContext, _ size: CGSize, _ bars: [Bucket], _ ticks: [ModelsAxis.Tick], plotLeft: CGFloat, highlighted: Int?) {
        let plot = plot(size, plotLeft: plotLeft)
        let line = Color.primary.opacity(0.12)
        let muted = Color.secondary
        let top = ticks.last?.value ?? 0
        let scale = top > 0 ? top : 1
        for tick in ticks {
            let y = plot.maxY - plot.height * tick.value / scale
            var path = Path()
            path.move(to: CGPoint(x: plot.minX, y: y))
            path.addLine(to: CGPoint(x: plot.maxX, y: y))
            context.stroke(path, with: .color(line), lineWidth: 0.5)
            context.draw(
                Text(tick.label).font(.system(size: 9)).foregroundStyle(muted),
                at: CGPoint(x: plot.minX - Self.tickGap, y: y), anchor: .trailing)
        }
        let step = plot.width / Double(max(1, bars.count))
        let gap = step >= 4 ? step * 0.2 : 0
        // A clickable chart marks the column under the pointer, so it reads as something to click.
        if let highlighted, bars.indices.contains(highlighted) {
            let column = CGRect(x: plot.minX + Double(highlighted) * step, y: plot.minY, width: max(1, step), height: plot.height)
            context.fill(Path(roundedRect: column, cornerRadius: min(3, step / 2)), with: .color(Color.primary.opacity(0.07)))
        }
        for (index, bar) in bars.enumerated() {
            var lower = 0.0
            let barX = plot.minX + Double(index) * step + gap / 2
            let barWidth = max(1, step - gap)
            var isFirst = true
            for segment in bar.segments where segment.value > 0 {
                let upper = lower + segment.value
                let rawBottom = plot.maxY - plot.height * lower / scale
                let rawTop = plot.maxY - plot.height * upper / scale
                // The 1pt gap between segments comes out of the segment itself, and the segment hangs
                // from its true top, so a stack never rises above its value on the axis.
                let gapBelow: CGFloat = isFirst ? 0 : 1
                let segHeight = max(1, rawBottom - rawTop - gapBelow)
                let rect = CGRect(x: barX, y: rawTop, width: barWidth, height: segHeight)
                let radius = min(2, barWidth / 2, segHeight / 2)
                context.fill(Path(roundedRect: rect, cornerRadius: radius), with: .color(model.color(forID: segment.modelID)))
                lower = upper
                isFirst = false
            }
        }
        guard !model.days.isEmpty else { return }
        if model.isHourly {
            // Hour boundaries 00, 06, 12, 18 and 24 for a calendar day, or rolling 24h hours.
            let startHour = model.days.first?.hour ?? 0
            let isCalendarDay = !model.isRolling24h || startHour == 0 || model.days.count < 24
            for step in stride(from: 0, through: 24, by: 6) {
                let anchor: UnitPoint = step == 0 ? .leading : step == 24 ? .trailing : .center
                let labelHour: Int
                if isCalendarDay {
                    labelHour = step
                } else if step < 24 {
                    labelHour = model.days[step].hour ?? step
                } else {
                    labelHour = ((model.days[23].hour ?? 23) + 1) % 24
                }
                context.draw(
                    Text(String(format: "%02d", labelHour)).font(.system(size: 9)).foregroundStyle(muted),
                    at: CGPoint(x: plot.minX + plot.width * Double(step) / 24, y: plot.maxY + 10), anchor: anchor)
            }
            return
        }
        let firstText = Text(String(model.days[0].date.rawValue.suffix(5))).font(.system(size: 9)).foregroundStyle(muted)
        let lastText = Text(String(model.days[model.days.count - 1].date.rawValue.suffix(5))).font(.system(size: 9)).foregroundStyle(muted)
        let firstWidth = context.resolve(firstText).measure(in: size).width
        let lastWidth = context.resolve(lastText).measure(in: size).width
        let dateTicks = ModelsAxis.dateTicks(
            dayCount: model.days.count,
            plotMinX: plot.minX,
            plotWidth: plot.width,
            firstLabelWidth: firstWidth,
            lastLabelWidth: lastWidth)
        for tick in dateTicks {
            let label = String(model.days[tick.dayIndex].date.rawValue.suffix(5))
            context.draw(
                Text(label).font(.system(size: 9)).foregroundStyle(muted),
                at: CGPoint(x: tick.x, y: plot.maxY + 10), anchor: tick.anchor)
        }
    }

    // MARK: - Tooltip

    private static let tooltipRowCap = 6

    /// A tooltip heading: the date for a day, `14:00` (start) or `15:00` (end) for an hour.
    private static func label(_ day: ModelsTabModel.Day, end: Bool) -> String {
        guard let hour = day.hour else { return day.date.rawValue }
        return String(format: "%02d:00", end ? hour + 1 : hour)
    }

    private func tooltip(_ bar: Bucket, maxWidth: CGFloat) -> some View {
        let first = Self.label(model.days[bar.days.lowerBound], end: false)
        let lastDay = Self.label(model.days[bar.days.upperBound - 1], end: true)
        let sorted = bar.segments.sorted { $0.value != $1.value ? $0.value > $1.value : $0.modelID < $1.modelID }
        // A "+1 more" row takes the same space as showing the 7th model itself.
        let shown = sorted.count == Self.tooltipRowCap + 1 ? sorted[...] : sorted.prefix(Self.tooltipRowCap)
        let extra = sorted.count - shown.count
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Text(first == lastDay ? first : "\(first) – \(lastDay)").font(.system(size: 11, weight: .semibold))
                Spacer(minLength: 0)
                Text(metric.format(bar.total)).font(.system(size: 11, weight: .semibold)).monospacedDigit()
            }
            ForEach(Array(shown.enumerated()), id: \.offset) { _, segment in
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 2).fill(model.color(forID: segment.modelID)).frame(width: 7, height: 7)
                    Text(ModelIdentity.displayName(segment.modelID)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 10)
                    Text(metric.format(segment.value)).monospacedDigit()
                }
                .font(.system(size: 11))
            }
            if extra > 0 {
                Text("+\(extra) more").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            if metric == .cost {
                let unpriced = bar.days.reduce(0) { $0 + model.days[$1].unpricedRequests }
                if unpriced > 0 {
                    Text("\(unpriced) records unpriced · partial total").font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            if sorted.isEmpty {
                Text("No usage").font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .padding(8)
        .frame(minWidth: min(130, maxWidth), maxWidth: min(220, maxWidth), alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.12)))
        .shadow(color: .black.opacity(0.16), radius: 8, y: 3)
    }
}

/// Places a chart tooltip at `ChartTooltipPlacement.origin` using its measured size in the same layout pass.
struct ChartTooltipLayout: Layout {
    let anchor: CGPoint

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            let origin = ChartTooltipPlacement.origin(anchor: anchor, size: size, container: bounds.size)
            subview.place(
                at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                anchor: .topLeading,
                proposal: ProposedViewSize(size)
            )
        }
    }
}

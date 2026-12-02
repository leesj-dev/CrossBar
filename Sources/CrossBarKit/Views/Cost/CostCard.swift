import AppKit
import CrossBarUsage
import SwiftUI

/// The Usage tab's Cost section: a period switcher (Today / Yesterday / Last 30 Days) over a donut
/// ring whose segments are each source's share of the selected metric, with the total in the center
/// and a ranked legend beside it. The title is a pull-down menu for Cost / Cost/MTok / Tokens. Data
/// comes from `CostSummary` over `UsageHistoryStore`; a period or metric with nothing to show uses a
/// quiet empty state instead of hiding the card.
///
/// Ported from the 0.7.16 release's `TotalSpendCard`.
struct CostCard: View {
    let history: UsageHistoryStore

    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var pickerNamespace

    /// The selected period survives popover closes and relaunches.
    @AppStorage(CostSetting.periodKey) private var periodRawValue = CostPeriod.today.rawValue
    /// The selected metric survives the same way.
    @AppStorage(CostSetting.metricKey) private var metricRawValue = CostMetric.cost.rawValue

    private var period: CostPeriod { CostPeriod(rawValue: periodRawValue) ?? .today }
    private var metric: CostMetric { CostMetric(rawValue: metricRawValue) ?? .cost }

    private var isLoading: Bool { history.isRefreshing && history.report.rows.isEmpty }

    var body: some View {
        let total = history.costTotal(for: period)
        let projection = total.projection(for: metric)
        VStack(alignment: .leading, spacing: DashboardGrid.headerGap) {
            header(total)
            card(total, projection)
        }
    }

    // MARK: - Header

    /// Section header matching the provider headers' scale: the title menu leading, the share
    /// control trailing where a provider header shows its mark.
    private func header(_ total: CostTotal) -> some View {
        HStack(spacing: 5) {
            metricMenu
            Image(systemName: "info.circle")
                .imageScale(.small)
                .foregroundStyle(.secondary)
                .hoverTooltip(Self.infoTooltip)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, DashboardGrid.cardPadding)
        .frame(height: DashboardGrid.headerHeight)
    }

    /// The title is itself the metric switch: a plain pull-down with no extra chrome.
    private var metricMenu: some View {
        Menu {
            ForEach(CostMetric.allCases) { option in
                Button {
                    metricRawValue = option.rawValue
                } label: {
                    if option == metric {
                        Label(option.title, systemImage: "checkmark")
                    } else {
                        Text(option.title)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(metric.title)
                    .font(DashboardGrid.headerFont)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityLabel("Cost Metric")
        .accessibilityValue(metric.title)
    }

    static let infoTooltip = "API-equivalent cost at current list prices (LiteLLM, OpenRouter and models.dev), from local history. Each request is priced on its own. Models without a published price count toward tokens only."

    // MARK: - Card

    private func card(_ total: CostTotal, _ projection: CostProjection) -> some View {
        VStack(spacing: 12) {
            periodPicker
            if projection.isEmpty {
                emptyState
            } else {
                CostRingContent(projection: projection)
            }
        }
        .padding(.horizontal, DashboardGrid.cardPadding)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .cardSurface()
        .animation(Motion.spring, value: periodRawValue)
        .animation(Motion.spring, value: metricRawValue)
    }

    /// A capsule segmented switcher in the app's own design language. The selected segment is a
    /// capsule that slides between segments via `matchedGeometryEffect`.
    private var periodPicker: some View {
        HStack(spacing: 2) {
            ForEach(CostPeriod.allCases) { candidate in
                periodSegment(candidate)
            }
        }
        .padding(3)
        .background(.quinary, in: Capsule())
        .frame(maxWidth: .infinity)
    }

    private func periodSegment(_ candidate: CostPeriod) -> some View {
        let isSelected = candidate == period
        return Button {
            periodRawValue = candidate.rawValue
        } label: {
            Text(candidate.shortLabel)
                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .background {
            if isSelected {
                Capsule()
                    .fill(.background)
                    .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
                    .matchedGeometryEffect(id: "costPeriod", in: pickerNamespace)
            }
        }
        .animation(Motion.spring, value: periodRawValue)
    }

    /// A metric/period combination with nothing to show never draws a fabricated zero ring.
    private var emptyState: some View {
        Text(isLoading ? "Reading local history…" : metric.emptyMessage)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 18)
    }
}

/// The ring + legend body. Slices come ranked by the selected metric from `CostTotal.projection`, so
/// the ring reads clockwise from 12 o'clock in the same order the legend reads top-down.
///
/// A period or metric switch morphs the arcs: each source's slice slides and resizes to its new
/// share. Swift Charts' `SectorMark` matches sectors by array position when animating, so a re-sort
/// would smear one source's arc into another's color mid-morph. The ring therefore draws its own
/// sectors: one `RingSectorShape` per source, keyed by source id, with the start/end angles as
/// `animatableData`.
struct CostRingContent: View {
    let projection: CostProjection

    private static let ringDiameter: CGFloat = 104
    private static let supportingPointSize: CGFloat = 12

    var body: some View {
        HStack(spacing: 18) {
            ring
            legend
        }
    }

    // MARK: - Ring

    /// Every slice is guaranteed at least this share of the circle, so a tiny source next to a
    /// dominant one still shows a visible sliver instead of vanishing. Presentation-only: the
    /// legend and center keep the true amounts.
    private static let minimumSliceShare = 0.025

    private var ring: some View {
        ZStack {
            ForEach(arcs) { arc in
                RingSectorShape(startFraction: arc.start, endFraction: arc.end)
                    .fill(CostPalette.color(for: arc.sourceID))
            }
            centerLabel
        }
        .frame(width: Self.ringDiameter, height: Self.ringDiameter)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: String {
        let center = formatValue(projection.centerValue, style: .full)
        let count = projection.slices.count
        let sources = count == 1 ? "source" : "sources"
        switch projection.metric {
        case .cost: return "Total cost \(center) across \(count) \(sources)"
        case .tokens: return "Total tokens \(center) across \(count) \(sources)"
        case .costPerMtok: return "Blended cost per megatoken \(center) across \(count) \(sources)"
        }
    }

    private struct RingArc: Identifiable, Equatable {
        let sourceID: String
        var start: Double
        var end: Double

        var id: String { sourceID }
    }

    /// The ranked slices as cumulative ring fractions, with the minimum-sliver floor applied and the
    /// result renormalized so the ring always closes exactly.
    private var arcs: [RingArc] {
        let totalDisplay = projection.slices.reduce(0) { $0 + $1.displayAmount }
        guard totalDisplay > 0 else { return [] }
        let floored = projection.slices.map { max($0.displayAmount / totalDisplay, Self.minimumSliceShare) }
        let sum = floored.reduce(0, +)
        guard sum > 0 else { return [] }

        var cursor = 0.0
        return zip(projection.slices, floored).map { slice, share in
            let width = share / sum
            defer { cursor += width }
            return RingArc(sourceID: slice.source.id, start: cursor, end: cursor + width)
        }
    }

    /// Quiet two-line center, a short primary on top and the unit underneath, so Cost/MTok (and big
    /// token totals) never force a long one-liner into the hole.
    private var centerLabel: some View {
        let center = MetricFormatter.totalSpendRingCenter(projection.centerValue, metric: projection.metric)
        return VStack(spacing: 1) {
            Text(center.primary)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(.primary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(center.unit)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .hoverTooltip(centerTooltip)
    }

    private var centerTooltip: String {
        let exact = formatValue(projection.centerValue, style: .full)
        if projection.isEstimated, projection.metric.usesDollarEstimateNote {
            return "\(exact) · Some models have no published price"
        }
        return exact
    }

    // MARK: - Legend

    /// Rows in the ring's ranked order (largest first), so scanning the ring clockwise from
    /// 12 o'clock matches reading the legend top-down.
    private var legend: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(projection.slices) { slice in
                legendRow(slice)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func legendRow(_ slice: CostProjectedSlice) -> some View {
        HStack(spacing: 7) {
            Circle()
                .fill(CostPalette.color(for: slice.source.id))
                .frame(width: 8, height: 8)
            Text(slice.source.name)
                .font(.system(size: Self.supportingPointSize))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 8)
            // Tokens always abbreviate in the legend (12.4M); cost modes keep exact cents.
            Text(formatValue(slice.displayAmount, style: legendValueStyle))
                .font(.system(size: Self.supportingPointSize, weight: .medium))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
    }

    private var legendValueStyle: MetricFormatter.Style {
        switch projection.metric {
        case .tokens: .row
        case .cost, .costPerMtok: .full
        }
    }

    private func formatValue(_ value: Double, style: MetricFormatter.Style) -> String {
        switch projection.metric {
        case .cost: MetricFormatter.number(value, kind: .dollars, style: style)
        case .tokens: MetricFormatter.number(value, kind: .count, style: style)
        case .costPerMtok: MetricFormatter.costPerMtok(value, style: style)
        }
    }
}

/// Stable per-source tints for the Cost ring and legend, so the chart and legend agree.
/// Keyed by source id only (never by rank or position), so a source keeps its color across period
/// switches and launches. CrossBar's provider cards draw monochrome marks and define no brand color,
/// so these two hexes are the ones 0.7.16's `TotalSpendPalette` used for Claude and Codex.
enum CostPalette {
    /// Brand tints ported from OpenUsage v0.7.16's `TotalSpendPalette`.
    private static let bySourceID: [String: Color] = [
        "claude": hex(0xDE7356),                              // Claude terracotta
        "codex": hex(0x10A37F),                               // OpenAI green
        "cursor": dynamic(light: 0x13120A, dark: 0xF5F5F7),   // Cursor brand black / near-white
        "grok": dynamic(light: 0x8E8E93, dark: 0x98989D),     // Grok slate
        "opencode": dynamic(light: 0x6E6E73, dark: 0xAEAEB2), // OpenCode gray
        "openrouter": hex(0x6467F2),                          // OpenRouter indigo
        "antigravity": hex(0x4285F4),                         // Google blue
        "copilot": hex(0xA855F7),                             // Copilot purple
        "amp": hex(0xF34E3F),                                 // Amp coral
        "zai": dynamic(light: 0x2D2D2D, dark: 0xD1D1D6)       // Z.ai charcoal
    ]

    /// Deterministic backstop for a source without an entry, keyed off its id.
    private static let fallback: [Color] = [hex(0x34C759), hex(0x5856D6), hex(0xFF2D55), hex(0xA2845E)]

    static func color(for sourceID: String) -> Color {
        if let brand = bySourceID[sourceID] { return brand }
        let stableHash = sourceID.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return fallback[stableHash % fallback.count]
    }

    private static func hex(_ value: UInt32) -> Color {
        Color(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }

    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let value = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(
                red: CGFloat((value >> 16) & 0xFF) / 255,
                green: CGFloat((value >> 8) & 0xFF) / 255,
                blue: CGFloat(value & 0xFF) / 255,
                alpha: 1
            )
        })
    }
}

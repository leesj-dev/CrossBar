import CrossBarUsage
import SwiftUI

/// The Models tab: metric and range menus, the total with its daily average, a stacked daily
/// chart and the model list. Content scrolls with the panel's scroll view like the Usage tab.
/// Clicking a day in the chart shows that day by hour; the back control or Esc returns to the days.
struct ModelsTabView: View {
    @Environment(UsageHistoryStore.self) private var history: UsageHistoryStore?
    @Environment(PopoverState.self) private var popover: PopoverState?

    @AppStorage(ModelsSetting.metricKey) private var metricRaw = ModelsMetric.total.rawValue
    @AppStorage(ModelsSetting.rangeKey) private var rangeRaw = ModelsRange.days30.rawValue
    @AppStorage(ModelsSetting.showExactTotalKey) private var showExactTotal = false
    @State private var hidden: Set<String> = ModelsSetting.hidden()

    private var metric: ModelsMetric { ModelsSetting.metric(metricRaw) }
    private var range: ModelsRange { ModelsSetting.range(rangeRaw) }
    private var focusDay: CrossBarUsage.UsageDay? { popover?.modelsFocusDay }

    private func setFocusDay(_ day: CrossBarUsage.UsageDay?) {
        guard let popover, popover.modelsFocusDay != day else { return }
        popover.modelsFocusDay = day
    }

    var body: some View {
        if let history {
            content(history)
        }
    }

    private func content(_ history: UsageHistoryStore) -> some View {
        let model = history.modelsTab(metric: metric, range: range, hidden: hidden, focusDay: focusDay)
        let isLoading = history.isRefreshing && history.report.rows.isEmpty
        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    picker(metric.title, ModelsMetric.allCases, selected: metric, label: "Metric") { metricRaw = $0.rawValue }
                    picker(range.title, ModelsRange.allCases, selected: range, label: "Range") {
                        rangeRaw = $0.rawValue
                        setFocusDay(nil)
                    }
                    Spacer(minLength: 0)
                    UsageScopeMenu(history: history)
                }
                if let focusDay {
                    hourlyHeader(focusDay, today: model.end)
                }
                totalSummary(model)
            }
            .padding(.horizontal, 4)
            VStack(spacing: 8) {
                if model.models.isEmpty {
                    Text(isLoading ? "Reading local history…" : model.isHourly ? "No usage on this day" : "No usage in this period")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                } else if let focusDay {
                    DailyTimelineChart(
                        model: model, metric: metric,
                        summary: """
                        Hourly timeline, \(metric.title), \
                        \(Self.title(focusDay, today: history.modelsTab(metric: metric, range: .days7, hidden: hidden).end)), \
                        total \(metric.format(model.total, compact: false))
                        """)
                } else if model.isHourly {
                    DailyTimelineChart(
                        model: model, metric: metric,
                        summary: "Hourly timeline, \(metric.title), \(range.title), total \(metric.format(model.total, compact: false))")
                } else {
                    DailyTimelineChart(
                        model: model, metric: metric,
                        summary: "Daily timeline, \(metric.title), \(range.title), total \(metric.format(model.total, compact: false))",
                        onSelectDay: { index in
                            guard model.days.indices.contains(index) else { return }
                            setFocusDay(model.days[index].date)
                        })
                        .accessibilityHint("Click a day to see it by hour")
                }
            }
            .padding(.horizontal, DashboardGrid.cardPadding)
            .padding(.top, 11)
            .padding(.bottom, 6)
            .frame(maxWidth: .infinity)
            .cardSurface()
            modelList(model)
                .transaction { $0.animation = nil }
        }
        .onChange(of: rangeRaw) { popover?.modelsFocusDay = nil }
    }

    /// The total on the left, the average on the right. A click on a total of tokens or requests shows
    /// every digit.
    private func totalSummary(_ model: ModelsTabModel) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Group {
                if metric.isInteger {
                    Button { showExactTotal.toggle() } label: {
                        Text(metric.format(model.total, compact: !showExactTotal))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(showExactTotal ? "Click to show abbreviated value" : "Click to show exact value")
                } else {
                    Text(model.costUnavailable ? "Unavailable" : metric.format(model.total))
                }
            }
            .font(.system(size: 22, weight: .semibold, design: .rounded))
            .minimumScaleFactor(0.8)
            Spacer(minLength: 0)
            Text("\(metric.format(model.average)) / \(model.isHourly ? "hour" : "day")")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .layoutPriority(1)
        }
        .monospacedDigit()
        .lineLimit(1)
    }

    /// The hourly view's heading: a back control on the left and `< Date >` centered.
    private func hourlyHeader(_ day: CrossBarUsage.UsageDay, today: CrossBarUsage.UsageDay) -> some View {
        let currentToday = history.map { CrossBarUsage.UsageDay(date: $0.referenceDate, timeZone: $0.reportTimeZone) } ?? today
        return ZStack {
            HStack {
                Button {
                    setFocusDay(nil)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Back")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                    .frame(minHeight: 20)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back to days")
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                Button {
                    setFocusDay(day.adding(days: -1))
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Previous day")
                Text(Self.title(day, today: currentToday))
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
                    .frame(width: 114)
                Button {
                    let next = day.adding(days: 1)
                    if next <= currentToday { setFocusDay(next) }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(day >= currentToday)
                .opacity(day >= currentToday ? 0.3 : 1)
                .accessibilityLabel("Next day")
            }
        }
    }

    /// `Today`, `Yesterday`, or `2026/12/02 Mon` for a "YYYY-MM-DD" day.
    static func title(_ day: CrossBarUsage.UsageDay, today: CrossBarUsage.UsageDay) -> String {
        if day == today { return "Today" }
        if day == today.adding(days: -1) { return "Yesterday" }
        let utc = TimeZone(identifier: "UTC")!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let parts = day.rawValue.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3,
              let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else { return day.rawValue }
        let weekday = date.formatted(
            Date.FormatStyle(locale: Locale(identifier: "en_US"), calendar: calendar, timeZone: utc).weekday(.abbreviated)
        )
        return "\(day.rawValue.replacingOccurrences(of: "-", with: "/")) \(weekday)"
    }

    private func picker<T: Identifiable & Equatable & RawRepresentable>(
        _ title: String, _ options: [T], selected: T, label: String, set: @escaping (T) -> Void
    ) -> some View where T.RawValue == String {
        Menu {
            ForEach(options) { option in
                Button {
                    set(option)
                } label: {
                    let text = (option as? ModelsMetric)?.title ?? (option as? ModelsRange)?.title ?? option.rawValue
                    if option == selected { Label(text, systemImage: "checkmark") } else { Text(text) }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(title).font(.system(size: 11, weight: .medium)).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(.secondary)
            }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(title)
    }

    @ViewBuilder
    private func modelList(_ model: ModelsTabModel) -> some View {
        if !model.models.isEmpty {
            VStack(spacing: 0) {
                ForEach(model.models, id: \.modelID) { item in
                    modelRow(item, color: model.color(forID: item.modelID))
                }
            }
            .padding(.horizontal, Theme.Spacing.s)
        }
    }

    private func modelRow(_ item: ModelsTabModel.ModelTotal, color: Color) -> some View {
        let isHidden = hidden.contains(item.modelID)
        let name = ModelIdentity.displayName(item.modelID)
        let value = metric.format(item.value)
        return Button {
            if isHidden { hidden.remove(item.modelID) } else { hidden.insert(item.modelID) }
            ModelsSetting.saveHidden(hidden)
        } label: {
            HStack(spacing: 8) {
                Circle().fill(color).frame(width: 8, height: 8)
                Text(name).lineLimit(1).strikethrough(isHidden)
                Spacer(minLength: 8)
                Text(value).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
            }
            .font(.system(size: 12))
            .frame(minHeight: DashboardGrid.rowHeight)
            .opacity(isHidden ? 0.45 : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverTooltip(
            metric == .cost && item.unpricedRequests > 0
                ? "\(item.unpricedRequests) records unpriced; displayed cost is partial." : nil)
        .accessibilityLabel("\(name), \(value), \(isHidden ? "hidden" : "shown")")
    }
}

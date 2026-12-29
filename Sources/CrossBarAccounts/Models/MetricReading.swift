import Foundation

package struct MetricReading: Hashable {
    static let noDataValue = "—"
    static let noDataDetail = "No data"

    package var title: String
    package let kind: MetricKind
    package var currencyCode: String?
    package let used: Double
    package var limit: Double?
    package var displayMode: MeterStyle = .used
    package var priorityLimits: PriorityLimits = .standard
    package var resetDisplayMode: ResetDisplayMode = .relative
    package var resetsAt: Date?
    package var expiriesAt: [Date] = []
    package var showsResetExpiries: Bool = false
    package var periodDurationMs: Int?
    var valueTextOverride: String?
    var unboundedValueWord: String?
    package var hasData: Bool = true
    package var values: [MetricValue] = []
    package var sessionStartSignal: SessionStartSignal?
    package var showsPaceMarks = false
    /// What is left of a grant: the row shows its share, the menu bar the amount left.
    package var isGrantedBalance = false

    package enum SessionStartSignal: Hashable {
        /// The provider supplies reset dates for untouched windows. Only exact zero usage marks them fresh.
        case zeroUsage
        /// A missing reset date is the fresh signal: by the time a row carries one, a reset instant
        /// means the window started. Claude's five-hour block is created by the first message, so it
        /// simply reports no `resets_at` until then. Zero usage is NOT trusted here:
        /// the API reports utilization in whole percents, so an in-flight window under 1% also reads
        /// 0 — the reset date is what tells the two apart.
        case missingResetDate
    }
    package var isBounded: Bool { limit != nil }

    package var hasMeterStyleToggle: Bool {
        hasData && isBounded && valueTextOverride == nil
    }

    var displayedValue: Double {
        guard displayMode == .remaining, let limit else { return used }
        return max(0, limit - used)
    }

    package var fraction: Double {
        guard let limit, limit > 0 else { return 0 }
        return min(max(roundedDisplayValue / limit, 0), 1)
    }

    package var remainingFraction: Double {
        guard let limit, limit > 0 else { return 0 }
        return min(max((limit - used) / limit, 0), 1)
    }

    package enum MeterSeverity: Hashable {
        case normal, warning, critical
    }

    /// A limit's color, and whether it is running low, from what's left alone. Time plays no part.
    package var severity: MeterSeverity {
        guard hasData, let limit, limit > 0 else { return .normal }
        let percentLeft = Int((remainingFraction * 100).rounded())
        if percentLeft <= priorityLimits.critical { return .critical }
        return percentLeft <= priorityLimits.warning ? .warning : .normal
    }

    package enum MeterState: Hashable {
        case noData
        case spent
        case runningOut
        case closeToLimit
        case healthy
        case unpaced
    }

    private var roundedDisplayValue: Double {
        roundedAtDisplayPrecision(displayedValue)
    }

    private func roundedAtDisplayPrecision(_ value: Double) -> Double {
        switch kind {
        case .percent: value.rounded()
        case .count: (value * 10).rounded() / 10
        case .dollars: (value * 100).rounded() / 100
        }
    }

    package var valueText: String {
        guard hasData else { return Self.noDataValue }
        if let valueTextOverride { return valueTextOverride }
        if isGrantedBalance, isBounded {
            return MetricFormatter.number(fraction * 100, kind: .percent, style: .row)
        }
        if let first = values.first {
            return MetricFormatter.number(first.number, kind: first.kind, style: .row, currencyCode: first.currencyCode)
        }
        return format(displayedValue)
    }

    package var menuBarValue: String {
        guard hasData else { return Self.noDataValue }
        if let valueTextOverride { return valueTextOverride }
        // To the cent, as the row shows only the share.
        if isGrantedBalance, let left = values.first?.number ?? limit.map({ $0 - used }) {
            return MetricFormatter.number(left, kind: kind, style: .row, currencyCode: currencyCode)
        }
        if let first = values.first {
            return MetricFormatter.number(first.number, kind: first.kind, style: .tray, currencyCode: first.currencyCode)
        }
        if kind == .percent, let limit, limit > 0 {
            return MetricFormatter.number(displayedValue / limit * 100, kind: .percent, style: .tray)
        }
        return MetricFormatter.number(displayedValue, kind: kind, style: .tray, currencyCode: currencyCode)
    }

    var unboundedDetail: String {
        unboundedFigures.joined(separator: " · ")
    }

    package var unboundedFigures: [String] {
        guard hasData else { return [Self.noDataDetail] }
        if let valueTextOverride { return [valueTextOverride] }
        if values.count == 1, values[0].kind == .dollars, let word = unboundedValueWord {
            return ["\(MetricFormatter.number(values[0].number, kind: .dollars, style: .row, currencyCode: values[0].currencyCode)) \(word)"]
        }
        if !values.isEmpty {
            let hasDollars = values.contains { $0.kind == .dollars }
            return values.filter { !hasDollars || $0.label != "credits" }.map { MetricFormatter.string(for: $0, style: .row) }
        }
        return ["\(valueText) \(unboundedValueWord ?? displayMode.label.lowercased())"]
    }

    static let expiryWarningWindow: TimeInterval = 7 * 24 * 60 * 60
    static let expiryCriticalWindow: TimeInterval = 48 * 60 * 60

    package static func expirySeverity(secondsRemaining: TimeInterval) -> MeterSeverity {
        if secondsRemaining <= expiryCriticalWindow { return .critical }
        if secondsRemaining <= expiryWarningWindow { return .warning }
        return .normal
    }

    /// The figure of a row carrying reset expiries warns in the colour of the reset that expires next;
    /// beyond the warning window it keeps the row's normal colour.
    package func expirySeverity(now: Date = Date()) -> MeterSeverity {
        guard hasData, let soonest = expiriesAt.min() else { return .normal }
        return Self.expirySeverity(secondsRemaining: soonest.timeIntervalSince(now))
    }

    package var resetCreditCount: Int {
        Int((values.first?.number ?? 0).rounded(.down))
    }

    private func format(_ value: Double) -> String {
        MetricFormatter.number(value, kind: kind, style: .row, currencyCode: currencyCode)
    }
}

extension MetricReading {
    private var paceContext: (limit: Double, resetsAt: Date, period: TimeInterval)? {
        guard hasData, let limit, limit > 0, let resetsAt,
              let periodDurationMs, periodDurationMs > 0 else { return nil }
        return (limit, resetsAt, TimeInterval(periodDurationMs) / 1000)
    }

    /// Nothing is left at the precision the row shows.
    var isSpent: Bool {
        guard hasData, let limit, limit > 0 else { return false }
        return roundedAtDisplayPrecision(limit - used) <= 0
    }

    package func meterState(now: Date = Date()) -> MeterState {
        guard hasData, let limit, limit > 0 else { return hasData ? .unpaced : .noData }
        if isSpent { return .spent }
        guard let pace = pace(now: now) else { return .unpaced }
        switch pace.status {
        case .ahead:
            return .healthy
        case .onTrack:
            let spare = Int(((1 - pace.projectedFraction) * 100).rounded())
            return spare >= 1 ? .closeToLimit : .runningOut
        case .behind:
            return .runningOut
        }
    }

    package func paceTooltip(now: Date = Date()) -> String? {
        if meterState(now: now) == .spent { return "Limit reached" }
        guard let pace = pace(now: now) else { return nil }
        let percent = { (share: Double) in Int((share * 100).rounded()) }
        switch pace.status {
        case .ahead: return "~\(percent(1 - pace.projectedFraction))% left at reset"
        case .onTrack: return "~\(percent(pace.projectedFraction))% used at reset"
        case .behind: return "~\(max(1, percent(pace.projectedFraction - 1)))% over limit at reset"
        }
    }

    private func pace(now: Date) -> (status: Pace.Status, projectedFraction: Double)? {
        guard !isFreshSessionWindow(now: now), let ctx = paceContext,
              let result = Pace.evaluate(used: used, limit: ctx.limit, resetsAt: ctx.resetsAt,
                                         periodDuration: ctx.period, now: now)
        else { return nil }
        guard result.status == .ahead || used / ctx.limit >= 0.05 else { return nil }
        return (result.status, result.projectedUsage / ctx.limit)
    }

    /// Where the bar or ring would reach by now at an even pace through the window, measured the way it fills.
    package func paceMark(now: Date = Date()) -> Double? {
        guard showsPaceMarks, let ctx = paceContext, roundedAtDisplayPrecision(ctx.limit - used) > 0, !isFreshSessionWindow(now: now),
              let share = Pace.elapsedShare(resetsAt: ctx.resetsAt, periodDuration: ctx.period, now: now) else { return nil }
        return displayMode == .remaining ? 1 - share : share
    }

    package func isFreshSessionWindow(now: Date = Date()) -> Bool {
        guard let signal = sessionStartSignal, hasData, limit != nil, used <= 0 else { return false }
        switch signal {
        case .zeroUsage:
            guard let resetsAt else { return false }
            return now < resetsAt
        case .missingResetDate:
            return resetsAt == nil
        }
    }
}

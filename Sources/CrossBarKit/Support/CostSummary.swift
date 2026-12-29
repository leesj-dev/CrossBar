import CrossBarAccounts
import CrossBarUsage
import Foundation

/// The period the Cost card can show.
enum CostPeriod: String, CaseIterable, Identifiable, Sendable {
    case today = "Today"
    case yesterday = "Yesterday"
    case last30 = "Last 30 Days"

    var id: String { rawValue }

    /// Compact segment title for the period switcher: "Last 30 Days" doesn't fit three across
    /// in the 340pt panel without shrinking every segment.
    var shortLabel: String {
        switch self {
        case .today: "Today"
        case .yesterday: "Yesterday"
        case .last30: "30 Days"
        }
    }
}

/// Which quantity the Cost card's ring, center and legend show. Menu order is declaration order.
enum CostMetric: String, CaseIterable, Identifiable, Sendable {
    case cost
    case costPerMtok
    case tokens

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cost: "Cost"
        case .costPerMtok: "Cost/MTok"
        case .tokens: "Tokens"
        }
    }

    /// Empty-state copy when no source qualifies for this metric in the selected period.
    var emptyMessage: String {
        switch self {
        case .cost: "No cost data for this period"
        case .costPerMtok: "No cost-per-token data for this period"
        case .tokens: "No token data for this period"
        }
    }
}

/// A history source the card breaks the total down by.
struct CostSource: Identifiable, Hashable, Sendable {
    let id: String
    let name: String

    static let claude = CostSource(id: "claude", name: "Claude")
    static let codex = CostSource(id: "codex", name: "Codex")
    static let antigravity = CostSource(id: "antigravity", name: "Antigravity")
    static let copilot = CostSource(id: "copilot", name: "Copilot")
    static let opencode = CostSource(id: "opencode", name: "OpenCode")
    static let grok = CostSource(id: "grok", name: "Grok")

    init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    init(_ harness: Harness) {
        switch harness {
        case .claude: self = .claude
        case .codex: self = .codex
        case .antigravity: self = .antigravity
        case .copilot: self = .copilot
        case .opencode: self = .opencode
        case .grok: self = .grok
        }
    }
}

/// One source's contribution to a period's total.
struct CostSlice: Identifiable, Equatable, Sendable {
    let source: CostSource
    /// Sum of the cost of rows that have a price.
    let amountUSD: Double
    /// Sum of `total` over every row.
    let tokenCount: Double
    /// Sum of `total` over rows that have a price (the Cost/MTok denominator).
    let pricedTokenCount: Double
    // True when any row has no price.

    var id: String { source.id }

    /// Dollars per million priced tokens for this source alone. `nil` when either side is missing.
    var costPerMtok: Double? {
        guard amountUSD > 0, pricedTokenCount > 0 else { return nil }
        return amountUSD / (pricedTokenCount / 1e6)
    }
}

/// One source's ready-to-draw contribution under a chosen metric.
struct CostProjectedSlice: Identifiable, Equatable, Sendable {
    let source: CostSource
    let displayAmount: Double

    var id: String { source.id }
}

/// A period's totals under one metric: ranked slices, and center value.
struct CostProjection: Equatable, Sendable {
    let metric: CostMetric
    let slices: [CostProjectedSlice]
    let centerValue: Double

    var isEmpty: Bool { slices.isEmpty }
}

/// A period's raw totals. Presentation (include / rank / center) is `projection(for:)`.
struct CostTotal: Equatable, Sendable {
    let period: CostPeriod
    let slices: [CostSlice]

    var isEmpty: Bool { slices.isEmpty }

    /// Filters, ranks and computes the center value for the selected metric.
    func projection(for metric: CostMetric) -> CostProjection {
        let included: [(slice: CostSlice, display: Double)] = slices.compactMap { slice in
            switch metric {
            case .cost:
                guard slice.amountUSD > 0 else { return nil }
                return (slice, slice.amountUSD)
            case .tokens:
                guard slice.tokenCount > 0 else { return nil }
                return (slice, slice.tokenCount)
            case .costPerMtok:
                guard let rate = slice.costPerMtok else { return nil }
                return (slice, rate)
            }
        }

        let ranked = included.sorted { lhs, rhs in
            if lhs.display != rhs.display { return lhs.display > rhs.display }
            return lhs.slice.source.name.localizedStandardCompare(rhs.slice.source.name) == .orderedAscending
        }

        let projected = ranked.map {
            CostProjectedSlice(source: $0.slice.source, displayAmount: $0.display)
        }

        let center: Double
        switch metric {
        case .cost:
            center = ranked.reduce(0) { $0 + $1.slice.amountUSD }
        case .tokens:
            center = ranked.reduce(0) { $0 + $1.slice.tokenCount }
        case .costPerMtok:
            let usd = ranked.reduce(0) { $0 + $1.slice.amountUSD }
            let priced = ranked.reduce(0) { $0 + $1.slice.pricedTokenCount }
            center = priced > 0 ? usd / (priced / 1e6) : 0
        }

        return CostProjection(metric: metric, slices: projected, centerValue: center)
    }
}

enum CostSummary {
    static func make(
        report: UsageReport,
        period: CostPeriod,
        now: Date,
        timeZone: TimeZone
    ) -> CostTotal {
        let today = CrossBarUsage.UsageDay(date: now, timeZone: timeZone)
        let days: ClosedRange<CrossBarUsage.UsageDay> = switch period {
        case .today: today...today
        case .yesterday: today.adding(days: -1)...today.adding(days: -1)
        case .last30: today.adding(days: -29)...today
        }

        struct Sum { var amount = 0.0, tokens = 0.0, priced = 0.0 }
        var sums: [Harness: Sum] = [:]
        var models = ShownModels()
        for row in report.rows where days.contains(row.date) {
            guard models.id(row.model) != nil else { continue }
            var sum = sums[row.harness] ?? Sum()
            let tokens = Double(row.tokens.total)
            sum.tokens += tokens
            sum.amount += row.cost
            sum.priced += Double(row.pricedTokens)
            sums[row.harness] = sum
        }

        let slices = Harness.allCases.compactMap { harness -> CostSlice? in
            guard let sum = sums[harness] else { return nil }
            return CostSlice(
                source: CostSource(harness), amountUSD: sum.amount, tokenCount: sum.tokens,
                pricedTokenCount: sum.priced)
        }
        return CostTotal(period: period, slices: slices)
    }
}

/// The Cost ring's two-line center: a short primary on top and a quiet unit underneath so
/// Cost/MTok doesn't cram `/MTok` into the hole.
struct CostRingCenter: Equatable {
    let primary: String
    let unit: String

    init(primary: String, unit: String) { (self.primary, self.unit) = (primary, unit) }

    init(_ value: Double, metric: CostMetric) {
        switch metric {
        case .cost:
            // Keep the `$`: the unit line still says "dollars" for clarity in the hole.
            self.init(primary: MetricFormatter.number(value, kind: .dollars, style: .tray), unit: "dollars")
        case .tokens:
            self = Self.tokens(value)
        case .costPerMtok:
            // `$1.37` with two decimals under 1k; abbreviated above. The unit line is `MTok`.
            self.init(primary: Self.costPerMtok(value), unit: "MTok")
        }
    }

    /// Dollar-rate figure for the Cost/MTok hole: `$` plus two decimals under 1k, abbreviated above.
    private static func costPerMtok(_ value: Double) -> String {
        if abs(value) >= 1000 {
            return "$" + value.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)).locale(MetricFormatter.locale))
        }
        return MetricFormatter.number(value, kind: .dollars, style: .full)
    }

    /// Token totals put the magnitude word on the second line (`392.0` / `million`, `2.60` / `billion`)
    /// so the hole stays short even when the total runs past a billion.
    private static func tokens(_ value: Double) -> CostRingCenter {
        let magnitude = abs(value)
        func scaled(_ divisor: Double, _ unit: String) -> CostRingCenter {
            let decimals = divisor >= 1_000_000_000 ? 2 : 1
            let precision: NumberFormatStyleConfiguration.Precision = divisor >= 1_000
                ? .fractionLength(decimals)
                : .fractionLength(0...1)
            return CostRingCenter(
                primary: (value / divisor).formatted(.number.precision(precision).locale(MetricFormatter.locale)),
                unit: unit)
        }
        if magnitude >= 999_950_000 { return scaled(1_000_000_000, "billion") }
        if magnitude >= 999_950 { return scaled(1_000_000, "million") }
        if magnitude >= 1_000 { return scaled(1_000, "thousand") }
        return scaled(1, "tokens")
    }
}

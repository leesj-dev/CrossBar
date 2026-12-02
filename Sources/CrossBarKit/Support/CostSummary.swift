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

    /// Dollar-backed modes carry the estimate note when any contributor has unpriced rows.
    var usesDollarEstimateNote: Bool {
        switch self {
        case .cost, .costPerMtok: true
        case .tokens: false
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
    /// True when any row has no price.
    let estimated: Bool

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
    let estimated: Bool

    var id: String { source.id }
}

/// A period's totals under one metric: ranked slices, center value and estimate flag.
struct CostProjection: Equatable, Sendable {
    let metric: CostMetric
    let slices: [CostProjectedSlice]
    let centerValue: Double
    let isEstimated: Bool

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
            CostProjectedSlice(source: $0.slice.source, displayAmount: $0.display, estimated: $0.slice.estimated)
        }

        let center: Double
        let estimated: Bool
        switch metric {
        case .cost:
            center = ranked.reduce(0) { $0 + $1.slice.amountUSD }
            estimated = ranked.contains { $0.slice.estimated }
        case .tokens:
            center = ranked.reduce(0) { $0 + $1.slice.tokenCount }
            estimated = false
        case .costPerMtok:
            let usd = ranked.reduce(0) { $0 + $1.slice.amountUSD }
            let priced = ranked.reduce(0) { $0 + $1.slice.pricedTokenCount }
            center = priced > 0 ? usd / (priced / 1e6) : 0
            estimated = ranked.contains { $0.slice.estimated }
        }

        return CostProjection(metric: metric, slices: projected, centerValue: center, isEstimated: estimated)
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
        let days: ClosedRange<CrossBarUsage.UsageDay>
        switch period {
        case .today: days = today...today
        case .yesterday: days = today.adding(days: -1)...today.adding(days: -1)
        case .last30: days = today.adding(days: -29)...today
        }

        struct Sum { var amount = 0.0, tokens = 0.0, priced = 0.0, estimated = false }
        var sums: [Harness: Sum] = [:]
        for row in report.rows where days.contains(row.date) {
            let id = ModelIdentity.id(row.model)
            guard id != ModelIdentity.autoReviewID else { continue }
            var sum = sums[row.harness] ?? Sum()
            let tokens = Double(row.tokens.total)
            sum.tokens += tokens
            sum.amount += row.cost
            sum.priced += Double(row.pricedTokens)
            if row.unpricedRequests > 0 { sum.estimated = true }
            sums[row.harness] = sum
        }

        let slices = Harness.allCases.compactMap { harness -> CostSlice? in
            guard let sum = sums[harness] else { return nil }
            return CostSlice(
                source: CostSource(harness), amountUSD: sum.amount, tokenCount: sum.tokens,
                pricedTokenCount: sum.priced, estimated: sum.estimated)
        }
        return CostTotal(period: period, slices: slices)
    }
}

import Foundation

/// The Cost card's persisted choices. Hiding the card only hides it: the history keeps refreshing,
/// because the Models tab reads the same store.
enum CostSetting {
    /// Whether the card shows at the top of the Usage tab. On by default.
    static let visibleKey = "crossbar.cost.visible"
    /// The selected period (Today / Yesterday / 30 Days).
    static let periodKey = "crossbar.cost.period"
    /// The selected metric (Cost / Cost/MTok / Tokens).
    static let metricKey = "crossbar.cost.metric"
}

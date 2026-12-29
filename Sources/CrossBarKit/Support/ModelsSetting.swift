import CrossBarUsage
import Foundation

/// The Models tab's persisted choices. Unknown stored values fall back to the defaults.
enum ModelsSetting {
    static let metricKey = "crossbar.models.metric"
    static let rangeKey = "crossbar.models.range"
    static let hiddenKey = "crossbar.models.hidden"
    static let showExactTotalKey = "crossbar.models.showExactTotal"

    static func metric(_ raw: String?) -> ModelsMetric { raw.flatMap(ModelsMetric.init(rawValue:)) ?? .total }
    static func range(_ raw: String?) -> ModelsRange { raw.flatMap(ModelsRange.init(rawValue:)) ?? .days30 }

    static func hidden(_ defaults: UserDefaults = .standard) -> Set<String> {
        Set((defaults.stringArray(forKey: hiddenKey) ?? []).map(ModelIdentity.id))
    }

    static func saveHidden(_ hidden: Set<String>, to defaults: UserDefaults = .standard) {
        defaults.set(hidden.sorted(), forKey: hiddenKey)
    }
}

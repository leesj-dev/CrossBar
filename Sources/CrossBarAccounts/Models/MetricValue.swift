import Foundation

package struct MetricValue: Hashable, Sendable, Codable {
    var number: Double
    package var kind: MetricKind
    var label: String?
    var currencyCode: String?
}

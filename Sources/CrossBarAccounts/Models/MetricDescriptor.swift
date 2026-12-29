import Foundation

package struct MetricDescriptor: Identifiable, Hashable {
    package let id: String
    package let cardID: String
    package let key: String
    let metricLabel: String
    package let sample: MetricReading
    var limitResources: [LimitResourceDescriptor] = []

    init(card: AccountCard, key: String, metricLabel: String, sample: MetricReading) {
        id = "\(card.id).\(key)"
        cardID = card.id
        self.key = key
        self.metricLabel = metricLabel
        self.sample = sample
    }

    package var title: String { sample.title }

    package static func == (lhs: MetricDescriptor, rhs: MetricDescriptor) -> Bool { lhs.id == rhs.id }
    package func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct LayoutState: Codable, Equatable {
    var hiddenMetricIDs: Set<String> = []
    var cardOrder: [String] = []
    var metricOrderByCard: [String: [String]] = [:]
    /// Accounts whose place in the order has been saved. A new account's place is worked out once and then kept.
    var seededCardIDs: Set<String> = []

    private enum CodingKeys: String, CodingKey {
        case hiddenMetricIDs
        case cardOrder = "providerOrder"
        case metricOrderByCard = "metricOrderByProvider"
        case seededCardIDs = "seededProviderIDs"
    }
}

extension LayoutState {
    /// A layout saved while this build had no hiding has none.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hiddenMetricIDs = try container.decodeIfPresent(Set<String>.self, forKey: .hiddenMetricIDs) ?? []
        cardOrder = try container.decode([String].self, forKey: .cardOrder)
        metricOrderByCard = try container.decode([String: [String]].self, forKey: .metricOrderByCard)
        seededCardIDs = try container.decode(Set<String>.self, forKey: .seededCardIDs)
    }
}

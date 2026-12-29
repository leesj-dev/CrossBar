import Foundation

/// The cards of the added accounts, and the metrics each of them can show.
package struct CardRegistry: Sendable {
    package let cards: [AccountCard]

    private let descriptorsByID: [String: MetricDescriptor]
    private let cardsByID: [String: AccountCard]
    private let descriptorsByCard: [String: [MetricDescriptor]]

    init(cards: [AccountCard], descriptors: [MetricDescriptor]) {
        var badges: [String: String] = [:]
        for accounts in Dictionary(grouping: cards.filter(\.isEnabled), by: \.kind).values where accounts.count > 1 {
            for (account, tag) in zip(accounts, AccountInitials.tags(for: accounts.map(\.accountName))) { badges[account.id] = tag }
        }
        let cards = cards.map { card in
            var card = card
            card.badge = badges[card.id]
            return card
        }
        self.cards = cards
        descriptorsByID = Dictionary(
            descriptors.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        cardsByID = Dictionary(
            cards.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var byCard: [String: [MetricDescriptor]] = [:]
        for descriptor in descriptors {
            byCard[descriptor.cardID, default: []].append(descriptor)
        }
        descriptorsByCard = byCard
    }

    package init(accounts: [Account]) {
        self.init(cards: accounts.map(AccountCard.init(account:)), descriptors: accounts.flatMap(\.metricDescriptors))
    }

    package func descriptor(id: String) -> MetricDescriptor? { descriptorsByID[id] }
    package func card(id: String) -> AccountCard? { cardsByID[id] }
    package func descriptors(for cardID: String) -> [MetricDescriptor] {
        descriptorsByCard[cardID] ?? []
    }

    package func orderedCardIDs(savedOrder: [String]) -> [String] {
        let known = Set(cards.map(\.id))
        var ordered = savedOrder.filter { known.contains($0) }
        let savedIDs = Set(ordered)
        for card in cards where !savedIDs.contains(card.id) {
            if let last = ordered.lastIndex(where: { cardsByID[$0]?.kind == card.kind }) {
                ordered.insert(card.id, at: last + 1)
            } else {
                ordered.append(card.id)
            }
        }
        return ordered
    }
}

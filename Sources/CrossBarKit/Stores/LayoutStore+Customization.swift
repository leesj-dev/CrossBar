import CrossBarAccounts

extension LayoutStore {
    func card(id: String) -> AccountCard? { registry.card(id: id) }

    var visibleDescriptors: [MetricDescriptor] { displayGroups.flatMap(\.metrics) }

    func orderedCardIDs() -> [String] {
        registry.orderedCardIDs(savedOrder: state.cardOrder)
    }

    func orderedCards() -> [AccountCard] {
        orderedCardIDs().compactMap { registry.card(id: $0) }
    }

    var displayGroups: [CardMetrics] {
        orderedCards().compactMap { card in
            let metrics = orderedSupportedMetrics(for: card.id).filter { isMetricShown($0.id) }
            return metrics.isEmpty ? nil : CardMetrics(card: card, metrics: metrics)
        }
    }

    func orderedSupportedMetrics(for cardID: String) -> [MetricDescriptor] {
        metricOrder(for: cardID).compactMap { registry.descriptor(id: $0) }
    }

    @discardableResult
    func reorderCard(dragged: String, target: String) -> Bool {
        guard let from = card(id: dragged)?.kind, let to = card(id: target)?.kind,
              from == to || registry.cards.count(where: { $0.kind == from || $0.kind == to }) == 2
        else { return false }
        return recordingUndoStep {
            let ordered = orderedCardIDs()
            guard let next = Self.reordered(ordered, dragged: dragged, target: target) else { return false }
            state.cardOrder = next
            return true
        }
    }

    @discardableResult
    func reorderFamily(dragged: String, target: String) -> Bool {
        recordingUndoStep {
            var families: [String] = []
            var members: [String: [String]] = [:]
            for card in orderedCards() {
                let family = card.kind.rawValue
                if members[family] == nil { families.append(family) }
                members[family, default: []].append(card.id)
            }
            guard let next = Self.reordered(families, dragged: dragged, target: target) else { return false }
            state.cardOrder = next.flatMap { members[$0] ?? [] }
            return true
        }
    }

    @discardableResult
    func reorderMetric(dragged: String, target: String, in cardID: String) -> Bool {
        recordingUndoStep {
            guard let next = Self.reordered(metricOrder(for: cardID), dragged: dragged, target: target) else {
                return false
            }
            state.metricOrderByCard[cardID] = next
            return true
        }
    }

    /// Pure reorder: remove `dragged`, reinsert it adjacent to `target` (after it when moving down, before
    /// it when moving up). Returns nil when either id is missing or they're identical. Mirrors the proven
    /// macOS drag-reorder math from crafcat7/Peakmon (Apache-2.0).
    static func reordered(_ ids: [String], dragged: String, target: String) -> [String]? {
        guard dragged != target,
              let from = ids.firstIndex(of: dragged),
              let to = ids.firstIndex(of: target) else { return nil }
        var next = ids
        next.remove(at: from)
        guard let adjusted = next.firstIndex(of: target) else { return nil }
        let insert = from < to ? adjusted + 1 : adjusted
        next.insert(dragged, at: insert)
        return next
    }
}

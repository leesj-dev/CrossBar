import CrossBarAccounts
import Observation
import SwiftUI

@MainActor
@Observable
final class LayoutStore {
    @ObservationIgnored var orderDidChange: (() -> Void)?
    var state = LayoutState() {
        didSet {
            if state.cardOrder != oldValue.cardOrder { orderDidChange?() }
        }
    }

    static let maxUndoDepth = 40
    private var undoSnapshots: [LayoutState] = []

    private(set) var registry: CardRegistry
    private let persistence: LayoutPersistence

    init(registry: CardRegistry, defaults: UserDefaults = .standard) {
        self.registry = registry
        persistence = LayoutPersistence(defaults: defaults)
        loadLayout()
    }

    func apply(registry: CardRegistry) {
        if Set(registry.cards.map(\.id)) != Set(self.registry.cards.map(\.id)) { undoSnapshots.removeAll() }
        self.registry = registry
        loadLayout()
    }

    private func loadLayout() {
        var saved = persistence.load() ?? LayoutState()
        let unseeded = registry.cards.filter { !saved.seededCardIDs.contains($0.id) }
        for card in unseeded { seed(card, into: &saved) }
        if !unseeded.isEmpty {
            saved.cardOrder = registry.orderedCardIDs(savedOrder: saved.cardOrder)
            persistence.save(saved)
        }

        state = LayoutState(
            hiddenMetricIDs: saved.hiddenMetricIDs.filter { registry.descriptor(id: $0) != nil },
            cardOrder: saved.cardOrder,
            metricOrderByCard: saved.metricOrderByCard.filter { registry.card(id: $0.key) != nil },
            seededCardIDs: saved.seededCardIDs.filter { registry.card(id: $0) != nil }
        )
    }

    /// Marks the card's first sight, so a later load doesn't treat it as new.
    private func seed(_ card: AccountCard, into saved: inout LayoutState) {
        saved.seededCardIDs.insert(card.id)
    }

    func isMetricShown(_ descriptorID: String) -> Bool {
        !state.hiddenMetricIDs.contains(descriptorID)
    }

    @discardableResult
    func setMetric(_ descriptorID: String, shown: Bool) -> Bool {
        guard registry.descriptor(id: descriptorID) != nil else { return false }
        return recordingUndoStep {
            shown ? state.hiddenMetricIDs.remove(descriptorID) != nil : state.hiddenMetricIDs.insert(descriptorID).inserted
        }
    }

    var canUndo: Bool { !undoSnapshots.isEmpty }

    func recordingUndoStep(_ reorder: () -> Bool) -> Bool {
        let before = state
        guard reorder() else { return false }
        undoSnapshots.append(before)
        if undoSnapshots.count > Self.maxUndoDepth { undoSnapshots.removeFirst() }
        persistence.save(state)
        return true
    }

    @discardableResult
    func undo() -> Bool {
        guard let snapshot = undoSnapshots.popLast() else { return false }
        state = snapshot
        persistence.save(state)
        return true
    }

    func metricOrder(for cardID: String) -> [String] {
        let valid = registry.descriptors(for: cardID).map(\.id)
        let validSet = Set(valid)
        var seen = Set<String>()
        let saved = (state.metricOrderByCard[cardID] ?? []).filter { id in
            validSet.contains(id) && seen.insert(id).inserted
        }
        return saved + valid.filter { !seen.contains($0) }
    }
}

import SwiftUI
import Observation

@MainActor
@Observable
final class LayoutStore {
    var state = LayoutState()

    static let maxUndoDepth = 40
    private var undoSnapshots: [LayoutState] = []

    private(set) var registry: WidgetRegistry
    private let persistence: LayoutPersistence

    init(registry: WidgetRegistry, defaults: UserDefaults = .standard) {
        self.registry = registry
        self.persistence = LayoutPersistence(defaults: defaults)
        loadLayout()
    }

    func apply(registry: WidgetRegistry) {
        if Set(registry.providers.map(\.id)) != Set(self.registry.providers.map(\.id)) { undoSnapshots.removeAll() }
        self.registry = registry
        loadLayout()
    }

    private func loadLayout() {
        var saved = persistence.load() ?? LayoutState()
        let unseeded = registry.providers.filter { !saved.seededProviderIDs.contains($0.id) }
        for provider in unseeded { seed(provider, into: &saved) }
        if !unseeded.isEmpty {
            saved.providerOrder = registry.orderedProviderIDs(savedOrder: saved.providerOrder)
            persistence.save(saved)
        }

        state = LayoutState(
            hiddenMetricIDs: saved.hiddenMetricIDs.filter { registry.descriptor(id: $0) != nil },
            providerOrder: saved.providerOrder,
            metricOrderByProvider: saved.metricOrderByProvider.filter { registry.provider(id: $0.key) != nil },
            seededProviderIDs: saved.seededProviderIDs.filter { registry.provider(id: $0) != nil },
            unifiedProviderKinds: saved.unifiedProviderKinds.filter(ProviderKind.unifiable.contains)
        )
    }

    /// Marks the provider's first sight, so a later load doesn't treat it as new.
    private func seed(_ provider: Provider, into saved: inout LayoutState) {
        saved.seededProviderIDs.insert(provider.id)
    }

    func isMetricShown(_ descriptorID: String) -> Bool {
        !state.hiddenMetricIDs.contains(descriptorID)
    }

    @discardableResult
    func setMetric(_ descriptorID: String, shown: Bool) -> Bool {
        setMetrics([descriptorID], shown: shown)
    }

    /// One undo step for them all, such as every account's copy of a unified limit.
    @discardableResult
    func setMetrics(_ descriptorIDs: [String], shown: Bool) -> Bool {
        recordingUndoStep {
            descriptorIDs.filter { registry.descriptor(id: $0) != nil }.reduce(false) { changed, id in
                if shown { return state.hiddenMetricIDs.remove(id) != nil || changed }
                return state.hiddenMetricIDs.insert(id).inserted || changed
            }
        }
    }

    /// Unify Multiple Accounts, saved per provider. Settings → Display and the provider's menu both set it.
    func unifiesAccounts(of kind: ProviderKind) -> Bool {
        state.unifiedProviderKinds.contains(kind)
    }

    @discardableResult
    func setUnifiesAccounts(_ unifies: Bool, of kind: ProviderKind) -> Bool {
        recordingUndoStep {
            unifies ? state.unifiedProviderKinds.insert(kind).inserted : state.unifiedProviderKinds.remove(kind) != nil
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

    func metricOrder(for providerID: String) -> [String] {
        let valid = registry.descriptors(for: providerID).map(\.id)
        let validSet = Set(valid)
        var seen = Set<String>()
        let saved = (state.metricOrderByProvider[providerID] ?? []).filter { id in
            validSet.contains(id) && seen.insert(id).inserted
        }
        return saved + valid.filter { !seen.contains($0) }
    }
}

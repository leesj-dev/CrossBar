extension [String] {
    /// Pure reorder: remove `dragged`, reinsert it adjacent to `target` (after it when moving down, before
    /// it when moving up). Returns nil when either id is missing or they're identical. Mirrors the proven
    /// macOS drag-reorder math from crafcat7/Peakmon (Apache-2.0).
    func reordered(dragged: String, target: String) -> [String]? {
        guard dragged != target,
              let from = firstIndex(of: dragged),
              let to = firstIndex(of: target) else { return nil }
        var next = self
        next.remove(at: from)
        guard let adjusted = next.firstIndex(of: target) else { return nil }
        let insert = from < to ? adjusted + 1 : adjusted
        next.insert(dragged, at: insert)
        return next
    }
}

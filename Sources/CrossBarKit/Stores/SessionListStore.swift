import CrossBarSessions
import Foundation
import Observation

/// This Mac's recent sessions, paged from newest to oldest. The first page loads at launch, when the panel opens,
/// and when the Sessions tab opens; scrolling further loads additional pages on demand.
@MainActor
@Observable
final class SessionListStore {
    static let defaultPageSize = 50

    private(set) var sessions: [SessionSummary] = []
    /// False until the first read finishes, so the tab can tell "not read yet" from "no sessions".
    private(set) var hasLoaded = false
    private(set) var hasMore = false
    private(set) var isLoadingMore = false

    @ObservationIgnored private let catalog: SessionCatalog
    @ObservationIgnored private let pageSize: Int
    @ObservationIgnored private var nextCursor: SessionPageCursor?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var lastLoadedAt: Date?

    init(catalog: SessionCatalog, pageSize: Int = defaultPageSize) {
        self.catalog = catalog
        self.pageSize = pageSize
    }

    /// Loads the first page (or refreshes the currently loaded depth so scrolling isn't reset on a re-read).
    /// A read already under way is joined: opening the panel and then the Sessions tab would otherwise read
    /// the whole catalog twice at once.
    func reload() async {
        if let reloadTask { return await reloadTask.value }
        let task = Task { await readFirstPage() }
        reloadTask = task
        await task.value
        reloadTask = nil
        lastLoadedAt = Date()
    }

    /// Skips when the last read is younger than `minimumInterval`: the panel reads the list as it opens, and
    /// switching back and forth to the Sessions tab would otherwise read the whole catalog on every visit.
    func reloadIfStale(minimumInterval: TimeInterval = 30) async {
        if let lastLoadedAt, Date().timeIntervalSince(lastLoadedAt) < minimumInterval { return }
        await reload()
    }

    private func readFirstPage() async {
        generation += 1
        let expectedGen = generation
        let catalog = catalog
        let targetCount = max(pageSize, sessions.count)
        let page = await Task.detached { catalog.loadPage(after: nil, pageSize: targetCount) }.value
        guard generation == expectedGen else { return }
        // An unchanged list is not assigned, so a reread during a tab switch does not re-lay the tab out.
        if page.sessions != sessions { sessions = page.sessions }
        hasMore = page.hasMore
        nextCursor = page.nextCursor
        hasLoaded = true
    }

    /// Appends the next older page of sessions.
    func loadMore() async {
        guard hasMore, !isLoadingMore, let cursor = nextCursor else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        let expectedGen = generation
        let catalog = catalog
        let pageSize = pageSize
        let page = await Task.detached { catalog.loadPage(after: cursor, pageSize: pageSize) }.value
        guard generation == expectedGen else { return }
        var seen = Set(sessions.map(\.id))
        var appended: [SessionSummary] = []
        for item in page.sessions where seen.insert(item.id).inserted {
            appended.append(item)
        }
        if !appended.isEmpty {
            sessions.append(contentsOf: appended)
        }
        hasMore = page.hasMore && !appended.isEmpty
        nextCursor = page.nextCursor
    }
}

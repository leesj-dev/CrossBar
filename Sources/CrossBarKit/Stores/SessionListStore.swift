import CrossBarLink
import CrossBarSessions
import Foundation
import Observation

/// The recent sessions of this Mac and the connected ones, paged from newest to oldest. The first page loads at launch,
/// when the panel opens, and when the Sessions tab opens; scrolling further loads additional pages on demand, and asks
/// the other Macs for more of theirs.
@MainActor
@Observable
final class SessionListStore {
    static let defaultPageSize = 50

    private(set) var sessions: [SessionSummary] = []
    /// False until the first read finishes, so the tab can tell "not read yet" from "no sessions".
    private(set) var hasLoaded = false
    private(set) var hasMore = false
    /// Whether another Mac has told any sessions.
    private(set) var hasOtherMacs = false
    private(set) var isLoadingMore = false

    /// Asks the other Macs for this many sessions each.
    @ObservationIgnored var onWanted: (Int) -> Void = { _ in }
    @ObservationIgnored private let catalog: SessionCatalog
    @ObservationIgnored private let pageSize: Int
    /// How long another Mac may take to answer.
    @ObservationIgnored private let patience: Duration
    /// This Mac's sessions, as far as they are loaded.
    @ObservationIgnored private var own: [SessionSummary] = []
    @ObservationIgnored private var others: [OtherMacSessions] = []
    /// How many sessions the other Macs have been asked for. One that told fewer has no more.
    @ObservationIgnored private var wanted = LinkSession.first
    @ObservationIgnored private var nextCursor: SessionPageCursor?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var lastLoadedAt: Date?

    init(catalog: SessionCatalog, pageSize: Int = defaultPageSize, patience: Duration = .seconds(5)) {
        self.catalog = catalog
        self.pageSize = pageSize
        self.patience = patience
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
        let targetCount = max(pageSize, own.count)
        let page = await Task.detached { catalog.loadPage(after: nil, pageSize: targetCount) }.value
        guard generation == expectedGen else { return }
        own = page.sessions
        nextCursor = page.hasMore ? page.nextCursor : nil
        hasLoaded = true
        combine()
    }

    /// Appends the next older sessions.
    func loadMore() async {
        guard hasMore, !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        let count = sessions.count
        // A Mac's next sessions can all be older than what another one still has to load.
        while hasMore, sessions.count == count, !Task.isCancelled {
            let isDone = isOwnNext ? await loadMoreOwn() : await loadMoreOfOthers()
            combine()
            guard isDone else { return }
        }
    }

    private func loadMoreOwn() async -> Bool {
        guard let cursor = nextCursor else { return false }
        let expectedGen = generation
        let catalog = catalog
        let pageSize = pageSize
        let page = await Task.detached { catalog.loadPage(after: cursor, pageSize: pageSize) }.value
        guard generation == expectedGen else { return false }
        var seen = Set(own.map(\.id))
        let appended = page.sessions.filter { seen.insert($0.id).inserted }
        own.append(contentsOf: appended)
        nextCursor = page.hasMore && !appended.isEmpty ? page.nextCursor : nil
        return true
    }

    /// Asks for more and waits a moment for it. What comes later shows up by itself.
    private func loadMoreOfOthers() async -> Bool {
        let asked = others.filter { $0.isOnline && $0.sessions.count >= wanted }.compactMap(\.sessions.last?.device)
        let before = wanted
        wanted += LinkSession.first
        onWanted(wanted)
        let end = ContinuousClock.now + patience
        while ContinuousClock.now < end, !Task.isCancelled,
              others.contains(where: { $0.isOnline && $0.sessions.count == before && $0.sessions.last?.device.map(asked.contains) == true }) {
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    // MARK: The other Macs

    func setOtherMacs(_ macs: [OtherMacSessions]) {
        let macs = macs.map { OtherMacSessions(isOnline: $0.isOnline, sessions: $0.sessions.sorted(by: Self.isNewer)) }
        guard macs != others else { return }
        others = macs
        // The pages in between would be missing.
        if !isLoadingMore { combine() }
    }

    /// This Mac's newest sessions, for the others.
    func newest(_ count: Int) async -> [SessionSummary] {
        // Joins the first read rather than reading every file twice.
        if !hasLoaded { await reload() }
        let catalog = catalog
        return await Task.detached(priority: .utility) { catalog.loadPage(pageSize: count).sessions }.value
    }

    private static func isNewer(_ one: SessionSummary, _ other: SessionSummary) -> Bool {
        one.lastActivity != other.lastActivity ? one.lastActivity > other.lastActivity : one.id < other.id
    }

    /// The oldest loaded session of this Mac and of each other that has more.
    private var ends: (own: SessionSummary?, others: [SessionSummary]) {
        (nextCursor == nil ? nil : own.last, others.filter { $0.sessions.count >= wanted }.compactMap(\.sessions.last))
    }

    private var isOwnNext: Bool {
        let ends = ends
        guard let own = ends.own else { return false }
        return !ends.others.contains { Self.isNewer($0, own) }
    }

    /// Shows every Mac's sessions down to where one of them has more to load.
    private func combine() {
        guard hasLoaded else { return }
        let ends = ends
        let end = ([ends.own].compactMap { $0 } + ends.others).min(by: Self.isNewer)
        var all = own
        if !others.isEmpty {
            // A session that went on elsewhere, or was copied, shows where it was used last.
            var seen = Set<String>()
            all = (own + others.flatMap(\.sessions)).sorted(by: Self.isNewer).filter { seen.insert($0.id).inserted }
        }
        if let end { all = all.filter { !Self.isNewer(end, $0) } }
        // An unchanged list is not assigned, so a reread during a tab switch does not re-lay the tab out.
        if all != sessions { sessions = all }
        if hasMore != (end != nil) { hasMore = end != nil }
        let hasOtherMacs = others.contains { !$0.sessions.isEmpty }
        if hasOtherMacs != self.hasOtherMacs { self.hasOtherMacs = hasOtherMacs }
    }
}

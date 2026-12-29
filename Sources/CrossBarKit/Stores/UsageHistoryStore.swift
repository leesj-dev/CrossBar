import CrossBarAccounts
import CrossBarSessions
import CrossBarUsage
import Foundation
import Observation

/// What the store collects from. `UsageCollector` is the real one; tests count calls with their own.
protocol UsageCollecting: Sendable {
    func collect(timeZone: TimeZone, parts: Bool) async throws -> UsageCollection
}

extension UsageCollector: UsageCollecting {
    /// The app shows rows and sessions, never the single events.
    func collect(timeZone: TimeZone, parts: Bool) async throws -> UsageCollection {
        try await collect(timeZone: timeZone, parts: parts, includeEvents: false)
    }
}

/// The local Claude Code and Codex history, collected off the main actor and shared by the Cost card
/// and the Models tab, with the usage that the other Macs told.
@MainActor
@Observable
final class UsageHistoryStore {
    /// The usage of the Macs in `scope`.
    private(set) var report = UsageReport.empty
    /// The usage on this Mac.
    @ObservationIgnored private var ownReport = UsageReport.empty
    /// What only this Mac's history tells, as the last refresh read it.
    @ObservationIgnored private(set) var local = LocalUsage()
    /// The usage of all Macs, for the sessions of this one: a session can go on elsewhere.
    @ObservationIgnored private var allReport = UsageReport.empty
    private(set) var otherMacs: [OtherMacUsage] = []
    /// All Macs when the chosen one isn't there any more.
    var scope: UsageScope {
        get {
            switch chosenScope {
            case .mac(let id) where !otherMacs.contains { $0.id == id }: .allMacs
            default: otherMacs.isEmpty ? .allMacs : chosenScope
            }
        }
        set {
            chosenScope = newValue
            defaults?.set(newValue.saved, forKey: UsageScope.key)
            combine()
        }
    }
    private var chosenScope: UsageScope
    /// The zone the current `report` was aggregated in. Day filters must use this same zone.
    private(set) var reportTimeZone = TimeZone.current
    private(set) var problem: UsageEngineError?
    private(set) var isRefreshing = false
    /// Whether the figures should have this Mac's usage in them, and don't.
    var lacksThisMac: Bool {
        if case .mac = scope { return false }
        return problem != nil && lastRefreshedAt == nil
    }
    /// What to say in place of figures, when there is more to say than that there was no usage.
    var emptyStatus: String? {
        if isRefreshing, report.rows.isEmpty { return "Reading local history…" }
        return lacksThisMac ? "Couldn’t read local history" : nil
    }
    /// When the last successful refresh finished.
    private(set) var lastRefreshedAt: Date?
    /// "Now" for day-based views. Moves on each refresh and each `syncClock()` (panel open), so a card
    /// left on screen across midnight shows the new day on the next open.
    private(set) var referenceDate: Date

    /// Whether this Mac's usage goes out to others, which takes it in parts.
    @ObservationIgnored var sharesUsage: @MainActor () -> Bool = { false }
    private var needsParts: Bool { !otherMacs.isEmpty || sharesUsage() }
    /// The adding up of several Macs that is under way.
    @ObservationIgnored private var joining: Task<Void, Never>?
    /// Called when a refresh brought a new report.
    @ObservationIgnored var didChange: (@MainActor () -> Void)?
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let collector: any UsageCollecting
    @ObservationIgnored private let timeZone: @Sendable () -> TimeZone
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var summaries: [SummaryKey: CostTotal] = [:]
    @ObservationIgnored private var modelsMemo: [ModelsKey: ModelsTabModel] = [:]
    @ObservationIgnored private var sessionUsageMemoKey: SessionUsageCacheKey?
    @ObservationIgnored private var sessionUsageMemo: [String: SessionUsageSummary?] = [:]
    /// The conversations that each Antigravity session started, by session id, and the report they were read for.
    private var childConversations: [String: (updatedAt: Date, keys: [String])] = [:]
    @ObservationIgnored private var readingChildren: Set<String> = []

    private struct SessionUsageCacheKey: Equatable {
        let updatedAt: Date
    }

    /// `children` are sessions the session started itself; their usage counts toward it.
    func cachedSessionUsage(forKey key: String, including children: [String] = []) -> SessionUsageSummary? {
        // Reading `report` here also has the row drawn again when a new one arrives.
        let cacheKey = SessionUsageCacheKey(updatedAt: report.updatedAt)
        if sessionUsageMemoKey != cacheKey {
            sessionUsageMemoKey = cacheKey
            sessionUsageMemo.removeAll(keepingCapacity: true)
        }
        if let cached = sessionUsageMemo[key] { return cached }
        let usage = children.compactMap { allReport.sessions[$0] }
            .reduce(allReport.sessions[key] ?? SessionUsage()) { $0.merging($1) }
        let summary = usage.requests > 0 ? SessionUsageSummary(usage) : nil
        sessionUsageMemo[key] = summary
        return summary
    }

    /// The session keys of the conversations an Antigravity session started. They are in files, which are read off the
    /// main thread once for each report: nil until the first read ends, and a later one keeps what was known meanwhile.
    func antigravityChildKeys(of session: SessionSummary, geminiHome: URL) -> [String]? {
        let id = session.sessionID, updatedAt = report.updatedAt
        let known = childConversations[id]
        if known?.updatedAt != updatedAt, readingChildren.insert(id).inserted {
            let usageKey = SessionUsageSummary.key(for: session)
            Task {
                let keys = await Self.readChildKeys(of: id, geminiHome: geminiHome)
                readingChildren.remove(id)
                sessionUsageMemo.removeValue(forKey: usageKey)
                childConversations[id] = (updatedAt, keys)
            }
        }
        return known?.keys
    }

    @concurrent
    private static func readChildKeys(of id: String, geminiHome: URL) async -> [String] {
        AntigravitySubagents.childIDs(of: id, geminiHome: geminiHome).map { "antigravity:\($0)" }
    }

    private struct SummaryKey: Hashable {
        let updatedAt: Date
        let period: CostPeriod
        let day: CrossBarUsage.UsageDay
    }

    init(
        collector: any UsageCollecting,
        defaults: UserDefaults? = nil,
        timeZone: @escaping @Sendable () -> TimeZone = { .current },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.collector = collector
        self.defaults = defaults
        chosenScope = UsageScope(saved: defaults?.string(forKey: UsageScope.key))
        self.timeZone = timeZone
        self.now = now
        referenceDate = now()
    }

    func syncClock() { referenceDate = now() }

    /// The day of `referenceDate` in the zone of the report.
    var today: CrossBarUsage.UsageDay { CrossBarUsage.UsageDay(date: referenceDate, timeZone: reportTimeZone) }

    /// The period's totals, computed once per (report, period, day) rather than on every view update.
    func costTotal(for period: CostPeriod) -> CostTotal {
        let key = SummaryKey(updatedAt: report.updatedAt, period: period, day: today)
        if let cached = summaries[key] { return cached }
        let total = CostSummary.make(
            report: report, period: period, now: referenceDate, timeZone: reportTimeZone)
        if summaries.count >= 12 { summaries.removeAll() }
        summaries[key] = total
        return total
    }

    /// A call while one is in flight does nothing. On an error (cancellation) the previous report stays.
    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        // The parts can become needed while a history is read without them.
        var withParts: Bool
        repeat {
            withParts = needsParts
            guard await collect(parts: withParts) else { return }
        } while !withParts && needsParts
    }

    /// Reads the history again when the last one was read without the parts.
    func collectMissingParts() {
        guard lastRefreshedAt != nil, local.parts == nil else { return }
        Task {
            if local.parts == nil { await refresh() }
        }
    }

    /// False when it failed.
    private func collect(parts: Bool) async -> Bool {
        let zone = timeZone()
        do {
            let collection = try await collector.collect(timeZone: zone, parts: parts)
            (ownReport, local) = (collection.report, collection.local)
            problem = nil
            reportTimeZone = zone
            lastRefreshedAt = now()
            combine()
            await combined()
            referenceDate = lastRefreshedAt ?? referenceDate
            didChange?()
            return true
        } catch is CancellationError {
            return false
        } catch {
            problem = error as? UsageEngineError ?? .failed(error.localizedDescription)
            // Engine stderr may contain private paths or account details.
            switch problem {
            case .notFound: AppLog.warn(.lifecycle, "usage engine missing")
            case .unreadable: AppLog.warn(.lifecycle, "usage engine output unreadable")
            default: AppLog.warn(.lifecycle, "usage history refresh failed")
            }
            if lastRefreshedAt == nil {
                reportTimeZone = zone
                ownReport.timeZone = zone.identifier
                referenceDate = now()
                combine()
                await combined()
            }
            return false
        }
    }

    func setOtherMacs(_ macs: [OtherMacUsage]) {
        guard macs != otherMacs else { return }
        otherMacs = macs
        combine()
    }

    /// Returns once `report` has the Macs and the scope as they are now.
    func combined() async {
        while let joining { await joining.value }
    }

    /// Adds up the Macs in `scope`, after the first local attempt. All history of several Macs takes long enough to
    /// be added up off the main actor; a later call drops the result of an earlier one.
    private func combine() {
        guard lastRefreshedAt != nil || problem != nil else { return }
        joining?.cancel()
        joining = nil
        guard !otherMacs.isEmpty else { return show(all: ownReport, chosen: ownReport) }
        // A history that was never read has no parts. One that was read without them would count a session twice that
        // another Mac has too, so this Mac stands alone until they are read.
        let parts = lastRefreshedAt == nil ? [:] : local.parts
        if parts == nil { collectMissingParts() }
        let (own, macs, scope) = (ownReport, otherMacs, scope)
        // Nothing has to be added up for this one.
        if scope == .thisMac { show(all: allReport, chosen: own) }
        joining = Task {
            let joined = await Self.join(own, parts: parts, macs: macs, scope: scope)
            guard !Task.isCancelled else { return }
            joining = nil
            show(all: joined.all, chosen: joined.chosen)
        }
    }

    @concurrent
    private static func join(
        _ own: UsageReport, parts: [Int: [UsagePart]]?, macs: [OtherMacUsage], scope: UsageScope
    ) async -> (all: UsageReport, chosen: UsageReport) {
        let all = parts.map { own.adding(macs.map(\.days), ownParts: $0) } ?? own
        let chosen = switch scope {
        case .allMacs: all
        case .thisMac: own
        case .mac(let id):
            UsageReport(rows: [], events: [], skipped: 0, timeZone: own.timeZone, updatedAt: own.updatedAt)
                .adding(macs.filter { $0.id == id }.map(\.days), ownParts: [:])
        }
        return (all, chosen)
    }

    private func show(all: UsageReport, chosen: UsageReport) {
        allReport = all
        report = chosen
        summaries.removeAll()
        modelsMemo.removeAll()
        sessionUsageMemoKey = nil
    }

    /// Skips when the last completed refresh is younger than `minimumInterval`: a collection that finds
    /// changed files rewrites the whole cache file.
    func refreshIfStale(minimumInterval: TimeInterval = 60) async {
        syncClock()
        if let lastRefreshedAt, now().timeIntervalSince(lastRefreshedAt) < minimumInterval { return }
        await refresh()
    }
}

extension UsageHistoryStore {
    /// The Models tab's figures, computed once per (report, choices, day) rather than on every view update.
    /// `focusDay` asks for that day by hour instead of the range by day.
    func modelsTab(
        metric: ModelsMetric, range: ModelsRange, hidden: Set<String>, focusDay: CrossBarUsage.UsageDay? = nil
    ) -> ModelsTabModel {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = reportTimeZone
        let currentHour = range == .hours24 ? calendar.dateInterval(of: .hour, for: referenceDate)?.start : nil
        let key = ModelsKey(
            updatedAt: report.updatedAt, rows: report.rows.count, metric: metric, range: range, hidden: hidden,
            today: today, focusDay: focusDay, currentHour: currentHour)
        if let cached = modelsMemo[key] { return cached }
        let model = ModelsTabModel(
            report: report, metric: metric, range: range, hiddenModels: hidden, today: today,
            focusDay: focusDay, timeZone: reportTimeZone, now: referenceDate)
        if modelsMemo.count >= 12 { modelsMemo.removeAll() }
        modelsMemo[key] = model
        return model
    }
}

struct ModelsKey: Hashable {
    let updatedAt: Date
    let rows: Int
    let metric: ModelsMetric
    let range: ModelsRange
    let hidden: Set<String>
    let today: CrossBarUsage.UsageDay
    let focusDay: CrossBarUsage.UsageDay?
    let currentHour: Date?
}

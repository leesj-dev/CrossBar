import CrossBarUsage
import Foundation
import Observation

/// What the store collects from. `UsageCollector` is the real one; tests count calls with their own.
protocol UsageCollecting: Sendable {
    func collect(timeZone: TimeZone, includeEvents: Bool) async throws -> UsageReport
}

extension UsageCollector: UsageCollecting {}

/// The local Claude Code and Codex history, collected off the main actor and shared by the Cost card
/// and the Models tab, with the usage that the other Macs told.
@MainActor
@Observable
final class UsageHistoryStore {
    /// The usage of the Macs in `scope`.
    private(set) var report = UsageReport.empty
    /// The usage on this Mac.
    @ObservationIgnored private(set) var ownReport = UsageReport.empty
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
    private(set) var isRefreshing = false
    /// When the last successful refresh finished.
    private(set) var lastRefreshedAt: Date?
    /// "Now" for day-based views. Moves on each refresh and each `syncClock()` (panel open), so a card
    /// left on screen across midnight shows the new day on the next open.
    private(set) var referenceDate: Date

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

    private struct SessionUsageCacheKey: Equatable {
        let updatedAt: Date
    }

    /// `childKeys` are sessions the session started itself; their usage counts toward it.
    func cachedSessionUsage(forKey key: String, including childKeys: () -> [String] = { [] }) -> SessionUsageSummary? {
        let cacheKey = SessionUsageCacheKey(updatedAt: report.updatedAt)
        if sessionUsageMemoKey != cacheKey {
            sessionUsageMemoKey = cacheKey
            sessionUsageMemo.removeAll(keepingCapacity: true)
        }
        if let cached = sessionUsageMemo[key] { return cached }
        let usage = childKeys().compactMap { allReport.sessions[$0] }
            .reduce(allReport.sessions[key] ?? SessionUsage()) { $0.merging($1) }
        let summary = usage.requests > 0 ? SessionUsageSummary(usage) : nil
        sessionUsageMemo[key] = summary
        return summary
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
        self.referenceDate = now()
    }

    func syncClock() { referenceDate = now() }

    /// The period's totals, computed once per (report, period, day) rather than on every view update.
    func costTotal(for period: CostPeriod) -> CostTotal {
        let key = SummaryKey(
            updatedAt: report.updatedAt, period: period,
            day: CrossBarUsage.UsageDay(date: referenceDate, timeZone: reportTimeZone))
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
        let zone = timeZone()
        do {
            ownReport = try await collector.collect(timeZone: zone, includeEvents: false)
            reportTimeZone = zone
            lastRefreshedAt = now()
            combine()
            referenceDate = lastRefreshedAt ?? referenceDate
            didChange?()
        } catch {
            AppLog.debug(.lifecycle, "usage history refresh did not finish: \(error.localizedDescription)")
        }
    }

    func setOtherMacs(_ macs: [OtherMacUsage]) {
        guard macs != otherMacs else { return }
        otherMacs = macs
        combine()
    }

    /// Adds up the Macs in `scope`, once this one has been read.
    private func combine() {
        guard lastRefreshedAt != nil else { return }
        allReport = otherMacs.isEmpty ? ownReport : ownReport.adding(otherMacs.map(\.days))
        report = switch scope {
        case .allMacs: allReport
        case .thisMac: ownReport
        case .mac(let id):
            UsageReport(rows: [], events: [], skipped: 0, timeZone: ownReport.timeZone, updatedAt: ownReport.updatedAt)
                .adding(otherMacs.filter { $0.id == id }.map(\.days))
        }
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
        let today = CrossBarUsage.UsageDay(date: referenceDate, timeZone: reportTimeZone)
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

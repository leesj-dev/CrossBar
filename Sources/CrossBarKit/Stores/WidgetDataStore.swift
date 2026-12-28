import Foundation
import Observation

@MainActor
@Observable
final class WidgetDataStore {
    @ObservationIgnored private var registry: WidgetRegistry
    @ObservationIgnored private var providersByID: [String: ProviderRuntime]
    private let cache: ProviderSnapshotCache
    private let defaults: UserDefaults
    private let now: () -> Date
    private let providerRefreshTimeout: TimeInterval
    private let offlineRetryDelays: [TimeInterval]

    private static let meterStyleKey = "meterStyle"
    private static let resetDisplayModeKey = "resetDisplayMode"
    private static let menuBarHiddenAccountsKey = "menuBarHiddenAccounts"
    private static let menuBarMergesKey = "menuBarMergesSameKind"
    private static let priorityWarningKey = "priorityWarning"
    private static let priorityCriticalKey = "priorityCritical"
    private static let paceMarksKey = "paceMarks"
    private static let slowProviderRefreshThreshold: TimeInterval = 10
    static let defaultProviderRefreshTimeout: TimeInterval = 120

    var snapshots: [String: ProviderSnapshot] = [:]
    private var inFlight: [String: Task<Result<ProviderSnapshot, RefreshFailure>, Never>] = [:]
    var refreshingProviderIDs: Set<String> { Set(inFlight.keys) }
    var lastRefreshAt: Date?

    private(set) var backoffs: [String: RefreshBackoff] = [:]
    /// Called when a reading, a failure or the list of accounts changed.
    @ObservationIgnored var didChange: (@MainActor () -> Void)?

    var meterStyle: WidgetDisplayMode {
        didSet { defaults.set(meterStyle.rawValue, forKey: Self.meterStyleKey) }
    }

    var resetDisplayMode: ResetDisplayMode {
        didSet { defaults.set(resetDisplayMode.rawValue, forKey: Self.resetDisplayModeKey) }
    }

    /// Accounts unchecked under Menu Bar Icons. Saved as the ones left out, so an account added later shows.
    private(set) var menuBarHiddenAccountIDs: Set<String> {
        didSet { defaults.set(Array(menuBarHiddenAccountIDs).sorted(), forKey: Self.menuBarHiddenAccountsKey) }
    }

    /// Checked accounts of one kind share a single menu bar mark, their limits side by side.
    var menuBarMergesSameKind: Bool {
        didSet { defaults.set(menuBarMergesSameKind, forKey: Self.menuBarMergesKey) }
    }

    func showsInMenuBar(_ providerID: String) -> Bool {
        !menuBarHiddenAccountIDs.contains(providerID)
    }

    func setShowsInMenuBar(_ shows: Bool, providerID: String) {
        if shows { menuBarHiddenAccountIDs.remove(providerID) } else { menuBarHiddenAccountIDs.insert(providerID) }
    }

    var priorityLimits: PriorityLimits {
        didSet {
            defaults.set(priorityLimits.warning, forKey: Self.priorityWarningKey)
            defaults.set(priorityLimits.critical, forKey: Self.priorityCriticalKey)
        }
    }

    /// Usage bars mark where usage would be at an even pace through the window.
    var showsPaceMarks: Bool {
        didSet { defaults.set(showsPaceMarks, forKey: Self.paceMarksKey) }
    }

    init(
        registry: WidgetRegistry,
        providers: [ProviderRuntime],
        cache: ProviderSnapshotCache = ProviderSnapshotCache(),
        defaults: UserDefaults = .standard,
        now: @escaping () -> Date = Date.init,
        providerRefreshTimeout: TimeInterval = WidgetDataStore.defaultProviderRefreshTimeout,
        offlineRetryDelays: [TimeInterval] = RefreshSetting.offlineRetryDelays,
    ) {
        precondition(providerRefreshTimeout > 0)
        self.registry = registry
        self.providersByID = Dictionary(uniqueKeysWithValues: providers.map { ($0.provider.id, $0) })
        self.cache = cache
        self.defaults = defaults
        self.now = now
        self.providerRefreshTimeout = providerRefreshTimeout
        self.offlineRetryDelays = offlineRetryDelays
        self.meterStyle = defaults.enumValue(forKey: Self.meterStyleKey, default: .remaining)
        self.resetDisplayMode = defaults.enumValue(forKey: Self.resetDisplayModeKey, default: .relative)
        self.menuBarHiddenAccountIDs = Set(defaults.stringArray(forKey: Self.menuBarHiddenAccountsKey) ?? [])
        self.menuBarMergesSameKind = defaults.object(forKey: Self.menuBarMergesKey) as? Bool ?? false
        self.priorityLimits = PriorityLimits(
            warning: defaults.object(forKey: Self.priorityWarningKey) as? Int ?? PriorityLimits.standard.warning,
            critical: defaults.object(forKey: Self.priorityCriticalKey) as? Int ?? PriorityLimits.standard.critical
        )
        self.showsPaceMarks = defaults.object(forKey: Self.paceMarksKey) as? Bool ?? false
        self.snapshots = cache.load(for: registry.providers)
        for (id, snapshot) in snapshots { providersByID[id]?.restore(snapshot) }
    }

    func apply(providers: [ProviderRuntime], registry: WidgetRegistry) {
        self.registry = registry
        let previous = providersByID
        providersByID = Dictionary(uniqueKeysWithValues: providers.map { ($0.provider.id, $0) })
        let ids = Set(providersByID.keys)
        for (id, task) in inFlight where providersByID[id] !== previous[id] { task.cancel() }
        inFlight = inFlight.filter { providersByID[$0.key] === previous[$0.key] }
        let next = snapshots.filter { ids.contains($0.key) }
        let removed = next.count < snapshots.count
        snapshots = next
        if removed { cache.save(next) }
        backoffs = backoffs.filter { ids.contains($0.key) }
        didChange?()
    }

    /// `maxAge` replaces the Refresh Every interval as the age below which a shown snapshot is kept.
    func refreshAll(force: Bool = false, includeManual: Bool = false, maxAge: TimeInterval? = nil) async {
        await refreshPass(registry.providers.map(\.id), force: force, includeManual: includeManual, maxAge: maxAge)
    }

    /// When the longest unread of the accounts was read that not every pass reads. Nil if one never was.
    var oldestManualReading: Date? {
        let readings = registry.providers.filter { !$0.kind.refreshesAutomatically }.map { snapshots[$0.id]?.refreshedAt }
        return readings.contains(nil) ? nil : readings.compactMap(\.self).min()
    }

    @discardableResult
    func refreshManualProviders(maxAge: TimeInterval = RefreshSetting.panelOpenMaxAge) async -> [RefreshOutcome] {
        let manualIDs = registry.providers
            .filter { !$0.kind.refreshesAutomatically }
            .map(\.id)
        guard !manualIDs.isEmpty else { return [] }
        return await refresh(providerIDs: manualIDs, force: false, includeManual: true, maxAge: maxAge)
    }

    private func refreshPass(_ providerIDs: [String], force: Bool, includeManual: Bool, maxAge: TimeInterval?) async {
        let start = ProcessInfo.processInfo.systemUptime
        AppLog.notice(.refresh, "batch start (\(providerIDs.count) providers, force=\(force))")
        let outcomes = await refresh(providerIDs: providerIDs, force: force, includeManual: includeManual, maxAge: maxAge)
        lastRefreshAt = now()
        let durationMs = durationMilliseconds(since: start)
        let refreshed = outcomes.count { $0 == .refreshed }
        let failed = outcomes.count { $0 == .failed }
        let cached = outcomes.count { $0 == .cacheHit }
        let backedOff = outcomes.count { $0 == .backedOff }
        AppLog.notice(.refresh, "batch end (\(durationMs)ms, \(refreshed) ok / \(failed) failed / \(cached) cached / \(backedOff) backed off)")
    }

    @discardableResult
    func refresh(providerIDs: [String], force: Bool, includeManual: Bool = false, maxAge: TimeInterval? = nil) async -> [RefreshOutcome] {
        let tasks = providerIDs.map { providerID in
            Task { await self.refresh(providerID: providerID, force: force, includeManual: includeManual, rereadHourly: force, maxAge: maxAge) }
        }
        var outcomes: [RefreshOutcome] = []
        outcomes.reserveCapacity(tasks.count)
        for task in tasks {
            outcomes.append(await task.value)
        }
        return outcomes
    }


    enum RefreshOutcome: Sendable { case refreshed, failed, cacheHit, skipped, backedOff }

    /// A refresh asked for from outside the app (`crossbar refresh`): like the Refresh button for this account,
    /// except that a read already running is waited for instead of being followed by another.
    @discardableResult
    func refreshOrJoin(providerID: String) async -> RefreshOutcome {
        if let running = inFlight[providerID] {
            AppLog.debug(.refresh, "joining \(providerID) refresh already in flight")
            if case .failure = await running.value { return .failed }
            return .refreshed
        }
        return await refresh(providerID: providerID, force: true, rereadHourly: true)
    }

    @discardableResult
    func refresh(
        providerID: String,
        force: Bool = false,
        includeManual: Bool = false,
        rereadHourly: Bool = false,
        maxAge: TimeInterval? = nil
    ) async -> RefreshOutcome {
        if !force, let provider = providersByID[providerID]?.provider {
            if !includeManual, !provider.kind.refreshesAutomatically { return .skipped }
            if includeManual, provider.needsAntigravitySignIn { return .skipped }
        }
        if !force, let shown = snapshots[providerID],
           (0..<(maxAge ?? RefreshSetting.interval(in: defaults))).contains(now().timeIntervalSince(shown.refreshedAt)) {
            AppLog.debug(.refresh, "cache hit \(providerID)")
            return .cacheHit
        }
        if !force { AppLog.debug(.refresh, "cache miss \(providerID)") }

        if let backoff = backoffs[providerID], backoff.holds(at: now(), forced: force) {
            AppLog.debug(.refresh, "backoff skip \(providerID) (\(Int(backoff.retryAt.timeIntervalSince(now())))s left)")
            return .backedOff
        }

        if let running = inFlight[providerID] {
            guard force else {
                AppLog.debug(.refresh, "cache skip \(providerID) (already in flight)")
                return .skipped
            }
            if case .failure(let failure) = await running.value, case .rateLimited = failure.kind {
                return .backedOff
            }
            if let next = inFlight[providerID], next != running {
                return await refresh(providerID: providerID, force: force, rereadHourly: rereadHourly, maxAge: maxAge)
            }
        }
        guard let provider = providersByID[providerID] else { return .skipped }
        let start = ProcessInfo.processInfo.systemUptime
        let work = Task { [providerRefreshTimeout, offlineRetryDelays] in
            var retries = provider.provider.kind.refreshesAutomatically ? offlineRetryDelays[...] : []
            while true {
                if rereadHourly { provider.forgetHourlyReads() }
                let result = await ProviderRefreshDeadline.run(timeout: providerRefreshTimeout) { () -> Result<ProviderSnapshot, RefreshFailure> in
                    guard !Task.isCancelled else { return .failure(RefreshFailure(error: CancellationError())) }
                    return await provider.refresh()
                }
                    ?? .failure(RefreshFailure(message: "Refresh timed out after \(Int(providerRefreshTimeout))s", kind: .refused))
                guard case .failure(let failure) = result, failure.kind == .offline, let delay = retries.popFirst() else { return result }
                AppLog.warn(.refresh, "\(providerID) offline: \(failure.message) Retrying in \(Int(delay.rounded(.up)))s.")
                guard (try? await Task.sleep(for: .seconds(delay))) != nil else { return result }
            }
        }
        inFlight[providerID] = work
        defer { if inFlight[providerID] == work { inFlight[providerID] = nil } }
        let result = await work.value
        guard providersByID[providerID] === provider else {
            AppLog.debug(.refresh, "dropped \(providerID) refresh; the account was removed")
            return .skipped
        }
        guard !Task.isCancelled else {
            AppLog.debug(.refresh, "cancelled \(providerID) refresh; keeping last-good snapshot")
            return .skipped
        }
        let durationMs = durationMilliseconds(since: start)
        if TimeInterval(durationMs) >= Self.slowProviderRefreshThreshold * 1000 {
            AppLog.warn(
                .refresh,
                "\(providerID) slow refresh (\(durationMs)ms, threshold=\(Int(Self.slowProviderRefreshThreshold * 1000))ms)"
            )
        }
        let snapshot: ProviderSnapshot
        switch result {
        case .failure(let failure): return recordFailure(failure, providerID: providerID)
        case .success(let refreshed): snapshot = refreshed
        }
        store(snapshot, for: providerID)
        AppLog.info(.refresh, "\(providerID) ok (\(durationMs)ms)")
        return .refreshed
    }

    func refreshHourlyReads() async {
        for id in registry.providers.map(\.id) {
            guard let provider = providersByID[id], inFlight[id] == nil, let snapshot = snapshots[id],
                  backoffs[id]?.holds(at: now(), forced: false) != true
            else { continue }
            let read = await ProviderRefreshDeadline.run(timeout: providerRefreshTimeout) {
                await provider.refreshHourlyReads(of: snapshot)
            }
            guard let read else {
                AppLog.warn(.refresh, "\(id) hourly reads timed out after \(Int(providerRefreshTimeout))s")
                continue
            }
            guard let updated = read, providersByID[id] === provider, snapshots[id] == snapshot else { continue }
            snapshots[id] = updated
            cache.save(snapshots)
            didChange?()
        }
    }

    private func recordFailure(_ failure: RefreshFailure, providerID: String) -> RefreshOutcome {
        let backoff = RefreshBackoff.after(failure, previous: backoffs[providerID], now: now())
        backoffs[providerID] = backoff
        didChange?()
        let wait = Int(backoff.retryAt.timeIntervalSince(now()))
        let retry = providersByID[providerID]?.provider.kind.refreshesAutomatically == true ? " Next try in \(wait)s." : ""
        AppLog.warn(.refresh, "\(providerID) failed: \(failure.message)\(retry)")
        return .failed
    }

    private func durationMilliseconds(since start: TimeInterval) -> Int {
        max(0, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
    }

    /// Installs a validated key's runtime and snapshot together. Reads started by the previous
    /// runtime can finish later, but the runtime identity check discards their results.
    func replaceProvider(_ provider: ProviderRuntime, snapshot: ProviderSnapshot) {
        let id = provider.provider.id
        inFlight.removeValue(forKey: id)?.cancel()
        providersByID[id] = provider
        store(snapshot, for: id)
    }

    private func store(_ snapshot: ProviderSnapshot, for providerID: String) {
        backoffs[providerID] = nil
        snapshots[providerID] = snapshot
        cache.save(snapshots)
        didChange?()
    }

    func errorMessage(for providerID: String) -> String? {
        backoffs[providerID].flatMap { $0.providerAsked ? nil : $0.message }
    }

    func notice(for providerID: String) -> String? {
        if backoffs[providerID] != nil { return errorMessage(for: providerID) }
        if providersByID[providerID]?.provider.needsAntigravitySignIn == true, snapshots[providerID] == nil, inFlight[providerID] == nil {
            return "Sign in again with the Antigravity CLI to read usage."
        }
        return snapshots[providerID]?.notice
    }

    func data(for descriptor: WidgetDescriptor) -> WidgetData {
        var result: WidgetData
        if let snapshot = snapshots[descriptor.providerID],
           let line = snapshot.line(label: descriptor.metricLabel),
           let data = resolve(line, descriptor: descriptor) {
            result = data
            result.title = snapshot.lineTitles?[descriptor.metricLabel] ?? result.title
        } else {
            result = descriptor.sample
            result.hasData = false
        }

        result.displayMode = meterStyle
        result.priorityLimits = priorityLimits
        result.resetDisplayMode = resetDisplayMode
        result.showsPaceMarks = showsPaceMarks
        return result
    }

    /// The accounts with their lines, in the order the dashboard shows them.
    func accounts(in groups: [ProviderMetrics]) -> [DashboardAccount] {
        families(in: groups).flatMap(\.accounts)
    }

    func families(in groups: [ProviderMetrics]) -> [DashboardFamily] {
        DashboardFamily.make(groups: groups, isWaiting: { provider in
            snapshots[provider.id] == nil && (provider.kind.refreshesAutomatically || inFlight[provider.id] != nil)
                && problem(for: provider.id) == nil
        }) {
            DashboardLine(descriptor: $0, data: data(for: $0))
        }
    }

    func plan(for providerID: String) -> String? {
        snapshots[providerID]?.plan
    }

    /// Why an account needs the user: its page says why and offers Sign In Again.
    /// Old values count only once a refresh has failed. Until then they are waiting for their next read, as on launch.
    func problem(for providerID: String) -> String? {
        notice(for: providerID) ?? (backoffs[providerID] == nil ? nil : stalenessHint(for: providerID))
    }

    func stalenessHint(for providerID: String) -> String? {
        let date = now()
        let backoff = backoffs[providerID]
        if backoff == nil, snapshots[providerID] == nil, providersByID[providerID]?.provider.antigravityProfileID != nil {
            return "Choose Refresh or press ⌘R."
        }
        if let backoff, backoff.providerAsked, date < backoff.retryAt {
            let name = providersByID[providerID]?.provider.displayName ?? "The provider"
            return "\(name) asked CrossBar to wait. Retrying at \(Formatters.compactClock(backoff.retryAt, now: date))."
        }
        if let snapshot = snapshots[providerID], snapshot.isStale(at: date),
           let duration = Formatters.duration(from: snapshot.refreshedAt, to: date) {
            return "Last updated \(duration) ago"
        }
        return backoff?.providerAsked == true ? "Waiting to retry after a rate limit." : nil
    }

    private func resolve(_ line: MetricLine, descriptor: WidgetDescriptor) -> WidgetData? {
        switch line {
        case .progress(_, let used, let limit, let format, let resetsAt, let periodDurationMs):
            let normalizedUsed = format == .percent ? ProviderParse.clampPercent(used) : used
            var result = WidgetData(
                title: descriptor.sample.title,
                kind: format.metricKind,
                currencyCode: format.currencyCode,
                used: normalizedUsed,
                limit: limit,
                resetsAt: resetsAt,
                periodDurationMs: periodDurationMs
            )
            result.sessionStartSignal = descriptor.sample.sessionStartSignal
            return result
        case .values(_, let values, let expiriesAt):
            var data = descriptor.sample
            data.values = values
            data.limit = nil
            data.expiriesAt = expiriesAt
            data.hasData = !data.values.isEmpty
            return data
        case .badge(_, let text):
            var data = descriptor.sample
            data.valueTextOverride = text
            return data
        }
    }

}

import CrossBarAccounts
import Foundation
import Observation

@MainActor
@Observable
final class LimitsStore {
    @ObservationIgnored private(set) var registry: CardRegistry
    @ObservationIgnored private var runtimes: [String: any LimitsReading]
    let display: DisplaySettings
    private let cache: AccountSnapshotCache
    private let defaults: UserDefaults
    let now: () -> Date
    private let refreshTimeout: TimeInterval
    private let offlineRetryDelays: [TimeInterval]

    private static let slowRefreshThreshold: TimeInterval = 10

    var snapshots: [String: AccountSnapshot] = [:]
    private var inFlight: [String: Task<Result<AccountSnapshot, RefreshFailure>, Never>] = [:]
    @ObservationIgnored private var joiners: [Task<Result<AccountSnapshot, RefreshFailure>, Never>: [CheckedContinuation<RefreshOutcome, Never>]] = [:]
    var refreshingCardIDs: Set<String> { Set(inFlight.keys) }
    var lastRefreshAt: Date?
    var refreshInterval: TimeInterval { RefreshSetting.interval(in: defaults) }

    private(set) var backoffs: [String: RefreshBackoff] = [:]
    /// Called when a reading, a failure or the list of accounts changed.
    @ObservationIgnored var didChange: (@MainActor () -> Void)?

    init(
        registry: CardRegistry,
        runtimes: [String: any LimitsReading],
        display: DisplaySettings,
        cache: AccountSnapshotCache,
        defaults: UserDefaults,
        now: @escaping () -> Date = Date.init,
        refreshTimeout: TimeInterval = RefreshDeadline.defaultTimeout,
        offlineRetryDelays: [TimeInterval] = RefreshSetting.offlineRetryDelays
    ) {
        precondition(refreshTimeout > 0)
        self.registry = registry
        self.runtimes = runtimes
        self.display = display
        self.cache = cache
        self.defaults = defaults
        self.now = now
        self.refreshTimeout = refreshTimeout
        self.offlineRetryDelays = offlineRetryDelays
        snapshots = cache.load(for: registry.cards)
        for (id, snapshot) in snapshots { runtimes[id]?.restore(snapshot) }
    }

    /// Nil for an account that isn't there.
    func runtime(for cardID: String) -> AccountRuntime? {
        runtimes[cardID] as? AccountRuntime
    }

    /// The sign-ins of all accounts.
    var signIns: [AccountSignIn] { runtimes.keys.compactMap { runtime(for: $0)?.signIn } }

    /// An account that stays keeps its runtime. Returns the ids of the accounts to read now: those that got a new
    /// runtime, and those no longer paused.
    func apply(
        _ accounts: [Account], registry: CardRegistry, makeRuntime: @MainActor (Account) -> any LimitsReading
    ) -> [String] {
        let paused = Set(self.registry.cards.filter { !$0.isEnabled }.map(\.id))
        self.registry = registry
        let previous = runtimes
        runtimes = Dictionary(uniqueKeysWithValues: accounts.map { ($0.cardID, previous[$0.cardID] ?? makeRuntime($0)) })
        for account in accounts { runtime(for: account.cardID)?.signIn.account = account }
        for id in previous.keys where runtimes[id] == nil { (previous[id] as? AccountRuntime)?.signIn.isRetired = true }
        for (id, task) in inFlight where runtimes[id] == nil || isPaused(id) { task.cancel() }
        inFlight = inFlight.filter { runtimes[$0.key] != nil }
        let next = snapshots.filter { runtimes[$0.key] != nil }
        let removed = next.count < snapshots.count
        snapshots = next
        if removed { cache.save(next) }
        backoffs = backoffs.filter { runtimes[$0.key] != nil }
        didChange?()
        return accounts.filter { previous[$0.cardID] == nil || ($0.isEnabled && paused.contains($0.cardID)) }.map(\.cardID)
    }

    /// `maxAge` replaces the Refresh Every interval as the age below which a shown snapshot is kept.
    func refreshAll(force: Bool = false, maxAge: TimeInterval? = nil) async {
        await refreshPass(registry.cards.map(\.id), force: force, maxAge: maxAge)
    }

    /// When the longest unread of the accounts was read that not every pass reads. Nil if one never was.
    var oldestManualReading: Date? {
        let readings = registry.cards.filter { $0.isEnabled && !$0.kind.refreshesAutomatically }.map { snapshots[$0.id]?.refreshedAt }
        return readings.contains(nil) ? nil : readings.compactMap(\.self).min()
    }

    @discardableResult
    func refreshManualCards(maxAge: TimeInterval = RefreshSetting.panelOpenMaxAge) async -> [RefreshOutcome] {
        let manualIDs = registry.cards
            .filter { $0.isEnabled && !$0.kind.refreshesAutomatically }
            .map(\.id)
        guard !manualIDs.isEmpty else { return [] }
        return await refresh(cardIDs: manualIDs, force: false, includeManual: true, maxAge: maxAge)
    }

    private func refreshPass(_ cardIDs: [String], force: Bool, maxAge: TimeInterval?) async {
        let start = ProcessInfo.processInfo.systemUptime
        AppLog.notice(.refresh, "batch start (\(cardIDs.count) accounts, force=\(force))")
        let outcomes = await refresh(cardIDs: cardIDs, force: force, maxAge: maxAge)
        lastRefreshAt = now()
        let durationMs = durationMilliseconds(since: start)
        let refreshed = outcomes.count { $0 == .refreshed }
        let failed = outcomes.count { $0 == .failed }
        let cached = outcomes.count { $0 == .cacheHit }
        let backedOff = outcomes.count { $0 == .backedOff }
        AppLog.notice(.refresh, "batch end (\(durationMs)ms, \(refreshed) ok / \(failed) failed / \(cached) cached / \(backedOff) backed off)")
    }

    /// A forced refresh of several accounts also rereads what is read hourly. For one account, `force` and
    /// `rereadHourly` are chosen separately.
    @discardableResult
    func refresh(cardIDs: [String], force: Bool, includeManual: Bool = false, maxAge: TimeInterval? = nil) async -> [RefreshOutcome] {
        let tasks = cardIDs.map { cardID in
            Task { await self.refresh(cardID: cardID, force: force, includeManual: includeManual, rereadHourly: force, maxAge: maxAge) }
        }
        var outcomes: [RefreshOutcome] = []
        outcomes.reserveCapacity(tasks.count)
        for task in tasks {
            outcomes.append(await task.value)
        }
        return outcomes
    }

    /// A refresh asked for from outside the app (`crossbar refresh`): like the Refresh button for this account,
    /// except that a read already running is waited for instead of being followed by another.
    @discardableResult
    func refreshOrJoin(cardID: String) async -> RefreshOutcome {
        if let running = inFlight[cardID] {
            AppLog.debug(.refresh, "joining \(cardID) refresh already in flight")
            // Only the owner knows whether the result was accepted, postponed or discarded.
            return await withCheckedContinuation { joiners[running, default: []].append($0) }
        }
        return await refresh(cardID: cardID, force: true, rereadHourly: true)
    }

    @discardableResult
    func refresh(
        cardID: String,
        force: Bool = false,
        includeManual: Bool = false,
        rereadHourly: Bool = false,
        maxAge: TimeInterval? = nil
    ) async -> RefreshOutcome {
        guard !isPaused(cardID) else { return .skipped }
        if !force, let card = registry.card(id: cardID) {
            if !includeManual, !card.kind.refreshesAutomatically { return .skipped }
            if includeManual, card.needsAntigravitySignIn { return .skipped }
        }
        if !force, let shown = snapshots[cardID],
           (0..<(maxAge ?? refreshInterval)).contains(now().timeIntervalSince(shown.refreshedAt)) {
            AppLog.debug(.refresh, "cache hit \(cardID)")
            return .cacheHit
        }
        if !force { AppLog.debug(.refresh, "cache miss \(cardID)") }

        if let backoff = backoffs[cardID], backoff.holds(at: now(), forced: force) {
            AppLog.debug(.refresh, "backoff skip \(cardID) (\(Int(backoff.retryAt.timeIntervalSince(now())))s left)")
            return .backedOff
        }

        if let running = inFlight[cardID] {
            guard force else {
                AppLog.debug(.refresh, "cache skip \(cardID) (already in flight)")
                return .skipped
            }
            if case .failure(let failure) = await running.value, case .rateLimited = failure.kind {
                return .backedOff
            }
            if let next = inFlight[cardID], next != running {
                return await refresh(cardID: cardID, force: force, rereadHourly: rereadHourly, maxAge: maxAge)
            }
            guard !isPaused(cardID) else { return .skipped }
        }
        guard let runtime = runtimes[cardID] else { return .skipped }
        let start = ProcessInfo.processInfo.systemUptime
        let retriesOffline = registry.card(id: cardID)?.kind.refreshesAutomatically == true
        let work = Task { [refreshTimeout, offlineRetryDelays] in
            var retries = retriesOffline ? offlineRetryDelays[...] : []
            while true {
                if rereadHourly { runtime.forgetHourlyReads() }
                let result = await RefreshDeadline.run(timeout: refreshTimeout) { () -> Result<AccountSnapshot, RefreshFailure> in
                    guard !Task.isCancelled else { return .failure(RefreshFailure(error: CancellationError())) }
                    return await runtime.refresh()
                }
                    ?? .failure(RefreshFailure(message: "Refresh timed out after \(Int(refreshTimeout))s", kind: .refused))
                guard case .failure(let failure) = result, failure.kind == .offline, let delay = retries.popFirst() else { return result }
                AppLog.warn(.refresh, "\(cardID) offline: \(failure.message) Retrying in \(Int(delay.rounded(.up)))s.")
                guard (try? await Task.sleep(for: .seconds(delay))) != nil else { return result }
            }
        }
        inFlight[cardID] = work
        var outcome = RefreshOutcome.skipped
        defer {
            if inFlight[cardID] == work { inFlight[cardID] = nil }
            for waiter in joiners.removeValue(forKey: work) ?? [] { waiter.resume(returning: outcome) }
        }
        let result = await work.value
        guard runtimes[cardID] === runtime else {
            AppLog.debug(.refresh, "dropped \(cardID) refresh; the account was removed")
            return .skipped
        }
        guard !isPaused(cardID) else {
            dropPaused(result, cardID: cardID)
            return .skipped
        }
        guard !Task.isCancelled else {
            AppLog.debug(.refresh, "cancelled \(cardID) refresh; keeping last-good snapshot")
            return .skipped
        }
        let durationMs = durationMilliseconds(since: start)
        warnIfSlow(cardID, durationMs)
        let snapshot: AccountSnapshot
        switch result {
        case .failure(let failure):
            outcome = recordFailure(failure, cardID: cardID)
            return outcome
        case .success(let refreshed): snapshot = refreshed
        }
        store(snapshot, for: cardID)
        AppLog.info(.refresh, "\(cardID) ok (\(durationMs)ms)")
        outcome = .refreshed
        return outcome
    }

    private func isPaused(_ cardID: String) -> Bool { registry.card(id: cardID)?.isEnabled == false }

    /// The provider's wish to wait holds for when the account is back too.
    private func dropPaused(_ result: Result<AccountSnapshot, RefreshFailure>, cardID: String) {
        if case .failure(let failure) = result, case .rateLimited = failure.kind { _ = recordFailure(failure, cardID: cardID) }
        AppLog.debug(.refresh, "dropped \(cardID) refresh; the account was disabled")
    }

    private func warnIfSlow(_ cardID: String, _ durationMs: Int) {
        guard TimeInterval(durationMs) >= Self.slowRefreshThreshold * 1000 else { return }
        AppLog.warn(.refresh, "\(cardID) slow refresh (\(durationMs)ms, threshold=\(Int(Self.slowRefreshThreshold * 1000))ms)")
    }

    func refreshHourlyReads() async {
        for id in registry.cards.filter(\.isEnabled).map(\.id) {
            guard let runtime = runtimes[id], inFlight[id] == nil, let snapshot = snapshots[id],
                  backoffs[id]?.holds(at: now(), forced: false) != true
            else { continue }
            let read = await RefreshDeadline.run(timeout: refreshTimeout) {
                await runtime.refreshHourlyReads(of: snapshot)
            }
            guard let read else {
                AppLog.warn(.refresh, "\(id) hourly reads timed out after \(Int(refreshTimeout))s")
                continue
            }
            guard let updated = read, runtimes[id] === runtime, snapshots[id] == snapshot else { continue }
            snapshots[id] = updated
            cache.save(snapshots)
            didChange?()
        }
    }

    private func recordFailure(_ failure: RefreshFailure, cardID: String) -> RefreshOutcome {
        guard failure.kind != .postponed else { return .skipped }
        let backoff = RefreshBackoff.after(failure, previous: backoffs[cardID], now: now())
        backoffs[cardID] = backoff
        didChange?()
        let wait = Int(backoff.retryAt.timeIntervalSince(now()))
        let retry = registry.card(id: cardID)?.kind.refreshesAutomatically == true ? " Next try in \(wait)s." : ""
        AppLog.warn(.refresh, "\(cardID) failed: \(failure.message)\(retry)")
        return .failed
    }

    private func durationMilliseconds(since start: TimeInterval) -> Int {
        max(0, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
    }

    /// Installs a validated sign-in's runtime and snapshot together. Reads started by the previous
    /// runtime can finish later, but the runtime identity check discards their results.
    func replaceRuntime(_ runtime: AccountRuntime, snapshot: AccountSnapshot) {
        let id = runtime.account.cardID
        inFlight.removeValue(forKey: id)?.cancel()
        self.runtime(for: id)?.signIn.isRetired = true
        runtimes[id] = runtime
        store(snapshot, for: id)
    }

    private func store(_ snapshot: AccountSnapshot, for cardID: String) {
        backoffs[cardID] = nil
        snapshots[cardID] = snapshot
        cache.save(snapshots)
        didChange?()
    }

    func data(for descriptor: MetricDescriptor) -> MetricReading {
        var result: MetricReading
        if let snapshot = snapshots[descriptor.cardID],
           let data = snapshot.data(for: descriptor) {
            result = data
        } else {
            result = descriptor.sample
            result.hasData = false
        }

        result.displayMode = display.meterStyle
        result.priorityLimits = display.priorityLimits
        result.resetDisplayMode = display.resetDisplayMode
        result.showsPaceMarks = display.showsPaceMarks
        return result
    }

    /// The accounts with their lines, in the order the dashboard shows them.
    func accounts(in groups: [CardMetrics]) -> [DashboardAccount] {
        families(in: groups).flatMap(\.accounts)
    }

    func families(in groups: [CardMetrics]) -> [DashboardFamily] {
        DashboardFamily.make(groups: groups, isWaiting: { card in
            snapshots[card.id] == nil && (card.kind.refreshesAutomatically || inFlight[card.id] != nil)
                && problem(for: card.id) == nil
        }) {
            DashboardLine(descriptor: $0, data: data(for: $0))
        }
    }

    func plan(for cardID: String) -> String? {
        snapshots[cardID]?.plan
    }
}

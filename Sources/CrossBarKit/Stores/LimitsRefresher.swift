import CrossBarAccounts
import Foundation
import Observation

/// Decides when the limits are read: on a schedule, on the Refresh button, when the panel opens, after use of
/// Antigravity and when the command line or another device asks.
@MainActor
@Observable
final class LimitsRefresher {
    private(set) var nextRefreshAt: Date?
    private(set) var isRefreshingNow = false
    @ObservationIgnored private var runningPass = false
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var manualRefreshTask: Task<Void, Never>?
    /// The last use of Antigravity on this Mac that its limits were read after.
    @ObservationIgnored private var antigravityUseRead: Date?
    @ObservationIgnored private var requestedRefreshes: [String: (token: UUID, task: Task<Void, Never>)] = [:]

    private let limitsStore: LimitsStore
    private let layout: LayoutStore
    private let usageHistory: UsageHistoryStore
    private let quotaNotifications: QuotaNotificationEvaluator
    private let defaults: UserDefaults
    /// What else has to happen once the accounts were read.
    private let afterPass: @MainActor () -> Void

    init(
        limitsStore: LimitsStore, layout: LayoutStore, usageHistory: UsageHistoryStore,
        quotaNotifications: QuotaNotificationEvaluator, defaults: UserDefaults, afterPass: @escaping @MainActor () -> Void
    ) {
        self.limitsStore = limitsStore
        self.layout = layout
        self.usageHistory = usageHistory
        self.quotaNotifications = quotaNotifications
        self.defaults = defaults
        self.afterPass = afterPass
    }

    deinit {
        refreshTask?.cancel()
        manualRefreshTask?.cancel()
    }

    func stop() {
        refreshTask?.cancel()
        refreshTask = nil
        manualRefreshTask?.cancel()
        manualRefreshTask = nil
        runningPass = false
        nextRefreshAt = nil
    }

    func refreshAccounts(_ ids: [String]) async {
        await limitsStore.refresh(cardIDs: ids, force: true)
        await evaluateQuotaNotifications()
    }

    /// The Refresh button. A press while one runs does nothing.
    func refreshNow() async {
        guard !isRefreshingNow else { return }
        isRefreshingNow = true
        // The history is re-read beside the accounts, skipping the one-minute staleness gate.
        async let history: Void = usageHistory.refresh()
        await limitsStore.refreshAll(force: true)
        afterPass()
        await history
        // Before the alerts, whose delivery can hang.
        isRefreshingNow = false
        await evaluateQuotaNotifications()
    }

    /// `crossbar refresh`: these accounts refresh as the Refresh button would refresh them, Antigravity's CLI
    /// read included. A request for an account whose requested refresh is still running waits for that one,
    /// so repeated requests never stack reads. Ids of accounts the app doesn't have are ignored.
    func refreshForRequest(accountIDs: [String]) async {
        let tasks = accountIDs.filter { layout.card(id: $0) != nil }.map { id in
            if let running = requestedRefreshes[id] { return running.task }
            let token = UUID()
            let task = Task { [weak self] in
                guard let self else { return }
                await limitsStore.refreshOrJoin(cardID: id)
                if requestedRefreshes[id]?.token == token { requestedRefreshes[id] = nil }
            }
            requestedRefreshes[id] = (token, task)
            return task
        }
        guard !tasks.isEmpty else { return }
        for task in tasks { await task.value }
        afterPass()
        await evaluateQuotaNotifications()
    }

    /// How a run of the refresh loop begins.
    enum LoopStart {
        /// App launch: the history is read in full.
        case launch
        /// Refresh Every changed: limits refresh by the new interval.
        case intervalChanged
        /// The panel opened on limits over a minute old. The panel refreshes the history itself.
        case panelOpened
    }

    func start() {
        guard refreshTask == nil else { return }
        runLoop(from: .launch)
    }

    /// Refresh Every changed: the next pass runs now and the loop follows the new interval.
    func intervalChanged() {
        // Phones and other Macs are told when a reading expires, which follows the interval.
        limitsStore.didChange?()
        guard refreshTask != nil, !runningPass else { return }
        runLoop(from: .intervalChanged)
    }

    /// Panel open: limits read over a minute ago refresh now, and the loop counts from this pass so
    /// the footer's countdown stays right. Failure backoff still holds.
    func refreshIfStale(now: Date = Date()) {
        guard refreshTask != nil else { return }
        refreshManualLimitsIfStale()
        if !runningPass, RefreshSetting.panelOpenNeedsRefresh(lastRefreshAt: limitsStore.lastRefreshAt, now: now) {
            runLoop(from: .panelOpened)
        }
    }

    /// `use` is the use of Antigravity that this reads the limits after.
    private func refreshManualLimitsIfStale(after use: Date? = nil) {
        guard manualRefreshTask == nil,
              layout.registry.cards.contains(where: { $0.isEnabled && !$0.kind.refreshesAutomatically }) else { return }
        manualRefreshTask = Task { [weak self] in
            defer { if !Task.isCancelled { self?.manualRefreshTask = nil } }
            guard let self else { return }
            let outcomes = await limitsStore.refreshManualCards(maxAge: RefreshSetting.panelOpenMaxAge)
            guard !Task.isCancelled, outcomes.contains(.refreshed) else { return }
            if let use { antigravityUseRead = use }
            await evaluateQuotaNotifications()
        }
    }

    /// Reads Antigravity's limits if the history has use of it that they were not read after. A read that fails or is
    /// left out stays due for the next pass.
    func refreshManualLimitsIfUsed() {
        guard let use = usageHistory.local.lastUse[.antigravity] else { return }
        let read = antigravityUseRead ?? limitsStore.oldestManualReading ?? use
        antigravityUseRead = read
        if use > read { refreshManualLimitsIfStale(after: use) }
    }

    private func evaluateQuotaNotifications() async {
        await quotaNotifications.evaluate(
            layout.visibleDescriptors,
            data: limitsStore.data(for:),
            isOn: { [defaults] in defaults.bool(forKey: $0.settingKey) },
            now: Date(),
            cardName: { [layout] id in layout.card(id: id)?.fullName ?? id }
        )
    }

    func runLoop(from loopStart: LoopStart) {
        refreshTask?.cancel()
        runningPass = true
        refreshTask = Task { [weak self, usageHistory, limitsStore] in
            var pass: LoopStart? = loopStart
            while !Task.isCancelled {
                // History collection runs beside the provider refresh and never delays it.
                self?.runningPass = true
                switch pass {
                case .launch: Task { [weak self] in
                        await usageHistory.refresh()
                        if self?.refreshTask != nil { self?.refreshManualLimitsIfUsed() }
                    }
                case .panelOpened: break
                case .intervalChanged, nil: Task { [weak self] in
                        await usageHistory.refreshIfStale()
                        if self?.refreshTask != nil { self?.refreshManualLimitsIfUsed() }
                    }
                }
                let maxAge = pass == .panelOpened ? RefreshSetting.panelOpenMaxAge : nil
                pass = nil
                await limitsStore.refreshAll(maxAge: maxAge)
                guard !Task.isCancelled else { return }
                self?.afterPass()
                // Before the alerts, whose delivery can hang.
                self?.runningPass = false
                let interval = limitsStore.refreshInterval
                self?.nextRefreshAt = Date().addingTimeInterval(interval)
                let next = ContinuousClock.now + .seconds(interval)
                await self?.evaluateQuotaNotifications()
                guard !Task.isCancelled else { return }
                try? await Task.sleep(until: next - .seconds(interval / 2), clock: .continuous)
                guard !Task.isCancelled else { return }
                await limitsStore.refreshHourlyReads()
                try? await Task.sleep(until: next, clock: .continuous)
            }
        }
    }
}

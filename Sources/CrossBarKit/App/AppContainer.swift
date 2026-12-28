import AppKit
import CrossBarSeats
import CrossBarSessions
import CrossBarUsage
import Foundation
import Observation

@MainActor
@Observable
final class AppContainer {
    typealias RuntimeFactory = @MainActor ([Account], [ProviderRuntime]) -> [ProviderRuntime]

    let accounts: AccountStore
    let layout: LayoutStore
    let dataStore: WidgetDataStore
    let renaming: AccountRenameStore
    /// The local Claude Code and Codex history behind the Cost card and the Models tab.
    let usageHistory: UsageHistoryStore
    let popover = PopoverState()
    let hideFromScreenShare: HideFromScreenShareSetting
    let launchAtLogin: LaunchAtLoginSetting
    let commandLineTool: CommandLineToolInstaller
    let sessionSync: SessionSyncStore
    let sessionList: SessionListStore
    let accountKeys: AccountKeyStore
    /// Which account each app on this Mac is signed in to, and the changes between them.
    let seats: SeatStore
    /// The limit history and the phone page.
    let link: LinkStore
    /// Nil in a development build, which has no appcast.
    let updater: (any AppUpdating)?
    private(set) var isRefreshingNow = false
    @ObservationIgnored private var bridge: LinkBridge?
    @ObservationIgnored private var providers: [ProviderRuntime]
    @ObservationIgnored private let makeRuntimes: RuntimeFactory
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var manualRefreshTask: Task<Void, Never>?
    /// The last use of Antigravity on this Mac that its limits were read after.
    @ObservationIgnored private var antigravityUseRead: Date?
    @ObservationIgnored private var requestedRefreshes: [String: (token: UUID, task: Task<Void, Never>)] = [:]

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let claudeSessions: ClaudeSessions
    @ObservationIgnored private let quotaNotifications = QuotaNotificationEvaluator()

    /// `seats` has no default, so a container made without one can't reach this Mac's sign-ins by accident. Without a
    /// `link` no server is started.
    init(
        accounts: AccountStore = AccountStore(),
        defaults: UserDefaults = .standard,
        http: any HTTPClient = URLSessionHTTPClient(),
        usageHistory: UsageHistoryStore,
        seats: SeatController,
        prepareSeats: @escaping @Sendable () async -> Void = {},
        runtimeFactory: RuntimeFactory? = nil,
        sessionSync: SessionSyncStore? = nil,
        sessionList: SessionListStore? = nil,
        link: LinkStore? = nil,
        updater: (any AppUpdating)? = nil
    ) {
        self.accounts = accounts
        self.defaults = defaults
        hideFromScreenShare = HideFromScreenShareSetting(defaults: defaults)
        launchAtLogin = LaunchAtLoginSetting(initialStatus: false)
        commandLineTool = CommandLineToolInstaller(initialStatus: .notInstalled)
        let claudeSessions = ClaudeSessions(defaults: defaults)
        self.claudeSessions = claudeSessions
        let makeRuntimes: RuntimeFactory = runtimeFactory ?? { currentAccounts, existing in
            ProviderCatalog.make(
                accounts: currentAccounts, vault: accounts.credentialVault, http: http,
                claudeSessions: claudeSessions, reusing: existing.compactMap { $0 as? AccountProviderRuntime }
            )
        }
        self.makeRuntimes = makeRuntimes
        let providers = makeRuntimes(accounts.accounts, [])
        let registry = WidgetRegistry.from(providers)
        let layout = LayoutStore(registry: registry, defaults: defaults)
        let dataStore = WidgetDataStore(
            registry: registry,
            providers: providers,
            cache: ProviderSnapshotCache(userDefaults: defaults),
            defaults: defaults
        )
        self.providers = providers
        self.layout = layout
        self.dataStore = dataStore
        renaming = AccountRenameStore(accounts: accounts)
        self.usageHistory = usageHistory
        // Constructing these reads nothing and starts nothing: the app starts the watcher, and the screens
        // refresh the rest.
        self.sessionSync = sessionSync ?? Self.makeStandardSessionSync()
        self.sessionList = sessionList ?? Self.makeStandardSessionList()
        let accountKeys = AccountKeyStore(defaults: defaults)
        self.accountKeys = accountKeys
        self.seats = SeatStore(controller: seats, keys: accountKeys, defaults: defaults, prepare: prepareSeats)
        self.link = link ?? LinkStore(defaults: defaults)
        self.updater = updater
        bridge = LinkBridge(container: self)
        accounts.didChange = { [weak self] in self?.syncAccounts() }
    }

    private static var standardHome: URL { FileManager.default.homeDirectoryForCurrentUser }

    static func makeStandardSessionSync() -> SessionSyncStore {
        let paths = SessionSyncPaths.standard(home: standardHome)
        let engine = SessionSyncEngine(paths: paths, isClaudeRunning: {
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.anthropic.claudefordesktop").contains { !$0.isTerminated }
        })
        return SessionSyncStore(engine: engine, sessionsRoot: paths.sessionsRoot, apiSessionsRoot: paths.apiSessionsRoot,
                                localStorage: paths.localStorage)
    }

    static func makeStandardSessionList() -> SessionListStore {
        SessionListStore(catalog: SessionCatalog(
            sources: .standard(environment: ProcessInfo.processInfo.environment, home: standardHome)))
    }

    /// The app's history store: the engine reads the real home's history and keeps its caches in Application
    /// Support. Nothing is read or created until the first refresh. Only the app calls this; tests pass their own store.
    static func makeStandardUsageHistory() -> UsageHistoryStore {
        UsageHistoryStore(collector: UsageCollector(engine: .standard()), defaults: .standard)
    }

    /// Moves the saved sign-ins of earlier versions into the Keychain. Only the app calls this, once it holds
    /// the single-instance lock.
    @Sendable
    static func migrateSavedSignIns() async {
        let report = await SignInMigration.live().run()
        if report.moved > 0 { AppLog.notice(.auth, "moved \(report.moved) saved sign-ins to the Keychain") }
        for reason in report.kept { AppLog.error(.auth, "a saved sign-in stays a file until the next launch: \(reason)") }
        if report.wasBusy { AppLog.warn(.auth, "saved sign-ins stay files until the next launch: an account change was running") }
    }

    /// Finds the accounts' keys. Claude's and ChatGPT's come from their last readings, the others from their
    /// saved credentials. Nothing waits for it: reading one can hang on a Keychain prompt nobody answers.
    private func updateAccountKeys() {
        Task {
            await accountKeys.update(
                accounts.accounts, vault: accounts.credentialVault,
                identities: dataStore.snapshots.compactMapValues(\.signInIdentity))
        }
    }

    /// Panel open: refresh the history unless a refresh finished a minute ago, and reread the session
    /// list so the Sessions tab shows at once when chosen.
    func refreshUsageHistoryIfStale() {
        usageHistory.syncClock()
        Task { await usageHistory.refreshIfStale() }
        Task { await sessionList.reload() }
        updateAccountKeys()
        Task {
            await seats.refresh()
            await seats.capture()
        }
    }

    deinit {
        refreshTask?.cancel()
        manualRefreshTask?.cancel()
    }

    func resetClaim(for providerID: String) -> ResetClaimService? {
        var expiries: [Date] = []
        if case .values(_, _, let dates)? = dataStore.snapshots[providerID]?.line(label: ClaudeResetGrantStatus.lineLabel) {
            expiries = dates
        }
        guard let runtime = providers.first(where: { $0.provider.id == providerID }) as? AccountProviderRuntime else { return nil }
        let rereadsResets = runtime.account.kind == .zai
        return runtime.resetClaimService(expiries: expiries) { [dataStore] in
            await dataStore.refresh(providerID: providerID, force: true, rereadHourly: rereadsResets)
        }
    }

    /// An OpenCode account still on the API key OpenCode took before its Console sign-in.
    func signsInWithKey(_ providerID: String) async -> Bool {
        guard let runtime = providers.first(where: { $0.provider.id == providerID }) as? AccountProviderRuntime,
              runtime.account.kind == .opencodeGo,
              case .apiKey? = try? await runtime.loadCredential() else { return false }
        return true
    }

    /// Saves a pasted key only once the account's usage read accepts it and the account is still added,
    /// so a refused key never replaces one that works and a removed account's key never comes back.
    func replaceKey(_ key: String, for providerID: String) async throws {
        try await replaceCredential(.apiKey(key.trimmingCharacters(in: .whitespacesAndNewlines)), for: providerID)
    }

    /// Keeps the account, its name and its place: only the sign-in changes, once its usage read works.
    func replaceCredential(_ credential: AccountCredential, for providerID: String) async throws {
        guard let runtime = providers.first(where: { $0.provider.id == providerID }) as? AccountProviderRuntime else { return }
        let account = runtime.account
        if let signedIn = credential.signInIdentity,
           let savedIdentity = try? accounts.credential(for: account.id)?.signInIdentity, savedIdentity != signedIn {
            throw ProviderError.unavailable("That's a different account. Sign in to this one, or use Add New Account.")
        }
        try accounts.checkForDuplicate(credential, kind: account.kind, organization: account.organization, excluding: account.id)
        // The new sign-in reads into its own runtime and vault: the previous sign-in's history and plan
        // can't be reused, and a refused token can't fall back on the stored one.
        let provisional = ProvisionalCredentialVault(credential)
        let replacement = AccountProviderRuntime(account: account, vault: provisional, http: runtime.http, claudeSessions: claudeSessions)
        replacement.antigravityUsage = runtime.antigravityUsage
        replacement.isCheckingNewSignIn = true
        let snapshot: ProviderSnapshot
        do {
            snapshot = try await replacement.readSnapshot(using: credential)
        } catch ProviderError.keyRejected(let message) {
            throw ProviderError.unavailable(message)
        }
        try Task.checkCancellation()
        await runtime.stopRenewals()
        do {
            try Task.checkCancellation()
            guard let index = providers.firstIndex(where: { $0.provider.id == providerID }) else { return }
            guard providers[index] === runtime else {
                throw ProviderError.unavailable("This account’s sign-in changed while CrossBar was checking it. Try again.")
            }
            // A read can renew the sign-in, so what's saved is what the read ended on.
            try accounts.replaceCredential(provisional.load(account.id) ?? credential, for: account.id)
            replacement.adopt(accounts.credentialVault)
            replacement.update(runtime.account) // The account may have been renamed during the read.
            providers[index] = replacement
            dataStore.replaceProvider(replacement, snapshot: snapshot)
            accountKeys.forget(account.id)
            updateAccountKeys()
        } catch {
            runtime.resumeRenewals()
            throw error
        }
    }

    /// Once the new sign-in reads usage, the sign-in sheet closes and the panel shows the Default Tab.
    func signInAgain(_ credential: AccountCredential, for providerID: String) async throws {
        try await replaceCredential(credential, for: providerID)
        popover.showDashboard(on: .preferred(in: defaults))
    }

    /// The Refresh button. A press while one runs does nothing.
    func refreshNow() async {
        guard !isRefreshingNow else { return }
        isRefreshingNow = true
        defer { isRefreshingNow = false }
        // The history is re-read beside the accounts, skipping the one-minute staleness gate.
        async let history: Void = usageHistory.refresh()
        await dataStore.refreshAll(force: true)
        updateAccountKeys()
        await history
    }

    /// `crossbar refresh`: these accounts refresh as the Refresh button would refresh them, Antigravity's CLI
    /// read included. A request for an account whose requested refresh is still running waits for that one,
    /// so repeated requests never stack reads. Ids of accounts the app doesn't have are ignored.
    func refreshForRequest(accountIDs: [String]) async {
        let known = Set(providers.map(\.provider.id))
        let tasks = accountIDs.filter(known.contains).map { id in
            if let running = requestedRefreshes[id] { return running.task }
            let token = UUID()
            let task = Task { [weak self] in
                guard let self else { return }
                await dataStore.refreshOrJoin(providerID: id)
                if requestedRefreshes[id]?.token == token { requestedRefreshes[id] = nil }
            }
            requestedRefreshes[id] = (token, task)
            return task
        }
        guard !tasks.isEmpty else { return }
        for task in tasks { await task.value }
        updateAccountKeys()
        await evaluateQuotaNotifications()
    }

    /// How a run of the refresh loop begins.
    private enum LoopStart {
        /// App launch: the history is read in full.
        case launch
        /// Refresh Every changed: limits refresh by the new interval.
        case intervalChanged
        /// The panel opened on limits over a minute old. The panel refreshes the history itself.
        case panelOpened
    }

    func startRefreshing() {
        guard refreshTask == nil else { return }
        launchAtLogin.refreshStatusInBackground()
        commandLineTool.refreshStatusInBackground()
        Task { await sessionList.reload() }
        seats.start()
        updateAccountKeys()
        link.start(macID: accountKeys.macID)
        runRefreshLoop(from: .launch)
    }

    /// Refresh Every changed: the next pass runs now and the loop follows the new interval.
    func refreshIntervalChanged() {
        guard refreshTask != nil else { return }
        runRefreshLoop(from: .intervalChanged)
    }

    /// Panel open: limits read over a minute ago refresh now, and the loop counts from this pass so
    /// the footer's countdown stays right. Failure backoff still holds.
    func refreshLimitsIfStale(now: Date = Date()) {
        guard refreshTask != nil else { return }
        refreshManualLimitsIfStale()
        if RefreshSetting.panelOpenNeedsRefresh(lastRefreshAt: dataStore.lastRefreshAt, now: now) {
            runRefreshLoop(from: .panelOpened)
        }
    }

    /// `use` is the use of Antigravity that this reads the limits after.
    private func refreshManualLimitsIfStale(after use: Date? = nil) {
        guard manualRefreshTask == nil,
              accounts.accounts.contains(where: { !$0.kind.refreshesAutomatically }) else { return }
        manualRefreshTask = Task { [weak self] in
            defer { self?.manualRefreshTask = nil }
            guard let self else { return }
            let outcomes = await dataStore.refreshManualProviders(maxAge: RefreshSetting.panelOpenMaxAge)
            guard !Task.isCancelled, outcomes.contains(.refreshed) else { return }
            if let use { antigravityUseRead = use }
            await evaluateQuotaNotifications()
        }
    }

    /// Reads Antigravity's limits if the history has use of it that they were not read after. A read that fails or is
    /// left out stays due for the next pass.
    func refreshManualLimitsIfUsed() {
        guard let use = usageHistory.ownReport.lastUse[.antigravity] else { return }
        let read = antigravityUseRead ?? dataStore.oldestManualReading ?? use
        antigravityUseRead = read
        if use > read { refreshManualLimitsIfStale(after: use) }
    }

    private func evaluateQuotaNotifications() async {
        await quotaNotifications.evaluate(
            layout.visibleDescriptors,
            data: dataStore.data(for:),
            isOn: { [defaults] in defaults.bool(forKey: $0.settingKey) },
            now: Date(),
            providerName: { [layout] id in layout.provider(id: id)?.fullName ?? id }
        )
    }

    private func runRefreshLoop(from loopStart: LoopStart) {
        refreshTask?.cancel()
        refreshTask = Task {
            var pass: LoopStart? = loopStart
            while !Task.isCancelled {
                // History collection runs beside the provider refresh and never delays it.
                let history = usageHistory
                switch pass {
                case .launch: Task { [weak self] in
                        await history.refresh()
                        self?.refreshManualLimitsIfUsed()
                    }
                case .panelOpened: break
                case .intervalChanged, nil: Task { [weak self] in
                        await history.refreshIfStale()
                        self?.refreshManualLimitsIfUsed()
                    }
                }
                let maxAge = pass == .panelOpened ? RefreshSetting.panelOpenMaxAge : nil
                pass = nil
                await dataStore.refreshAll(maxAge: maxAge)
                updateAccountKeys()
                // A replaced loop leaves the rest to its successor.
                guard !Task.isCancelled else { return }
                await evaluateQuotaNotifications()
                let interval = RefreshSetting.interval(in: defaults)
                let next = ContinuousClock.now + .seconds(interval)
                try? await Task.sleep(until: next - .seconds(interval / 2), clock: .continuous)
                guard !Task.isCancelled else { return }
                await dataStore.refreshHourlyReads()
                try? await Task.sleep(until: next, clock: .continuous)
            }
        }
    }

    private func syncAccounts() {
        let previous = providers.map { ObjectIdentifier($0) }
        providers = makeRuntimes(accounts.accounts, providers)
        let registry = WidgetRegistry.from(providers)
        layout.apply(registry: registry)
        if let id = popover.customizeProviderID, registry.provider(id: id) == nil {
            popover.customizeProviderID = nil
        }
        dataStore.apply(providers: providers, registry: registry)
        for runtime in providers where !previous.contains(ObjectIdentifier(runtime)) {
            Task { await dataStore.refresh(providerID: runtime.provider.id, force: true) }
        }
        updateAccountKeys()
        bridge?.accountsChanged()
    }
}

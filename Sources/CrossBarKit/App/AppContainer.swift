import CrossBarAccounts
import CrossBarSeats
import Foundation
import Observation
import SwiftUI

@MainActor
@Observable
final class AppContainer {
    let accounts: AccountStore
    let layout: LayoutStore
    let limitsStore: LimitsStore
    let display: DisplaySettings
    let limits: LimitsRefresher
    let signInReplacement: SignInReplacement
    let logins: ProviderLogins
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
    @ObservationIgnored private var bridge: LinkBridge?
    private let defaults: UserDefaults
    private let catalog: ProviderCatalog
    private let makeRuntime: @MainActor (Account) -> any LimitsReading
    /// Finds the accounts' keys. Claude's and ChatGPT's come from their last readings, the others from their
    /// saved credentials. Nothing waits for it: reading one can hang on a Keychain prompt nobody answers.
    private let updateAccountKeys: @MainActor () -> Void

    /// Nothing that reaches this Mac's sign-ins, folders or the network has a default, so a container can't get there
    /// by accident: `live` passes the real ones. Without a `link` no server is started.
    init(
        accounts: AccountStore,
        defaults: UserDefaults,
        http: any HTTPClient,
        antigravityUsage: @escaping AntigravityUsageSource.Usage,
        logins: ProviderLogins,
        usageHistory: UsageHistoryStore,
        seats: SeatController,
        prepareSeats: @escaping @Sendable () async -> Void = {},
        makeRuntime: (@MainActor (Account) -> any LimitsReading)? = nil,
        sessionSync: SessionSyncStore,
        sessionList: SessionListStore,
        link: LinkStore? = nil,
        quotaNotifications: QuotaNotificationEvaluator = QuotaNotificationEvaluator(),
        updater: (any AppUpdating)? = nil
    ) {
        self.accounts = accounts
        self.defaults = defaults
        self.logins = logins
        hideFromScreenShare = HideFromScreenShareSetting(defaults: defaults)
        launchAtLogin = LaunchAtLoginSetting(initialStatus: false)
        commandLineTool = CommandLineToolInstaller(initialStatus: .notInstalled)
        let catalog = ProviderCatalog(
            http: http, claudeSessions: ClaudeSessions(defaults: defaults), codexClaims: CodexUnsettledClaims(defaults: defaults),
            antigravityUsage: antigravityUsage
        )
        self.catalog = catalog
        let makeRuntime = makeRuntime ?? { catalog.runtime(for: $0, vault: accounts.credentialVault) }
        self.makeRuntime = makeRuntime
        let registry = CardRegistry(accounts: accounts.accounts)
        let layout = LayoutStore(registry: registry, defaults: defaults)
        let display = DisplaySettings(defaults: defaults)
        let limitsStore = LimitsStore(
            registry: registry,
            runtimes: Dictionary(uniqueKeysWithValues: accounts.accounts.map { ($0.cardID, makeRuntime($0)) }),
            display: display,
            cache: AccountSnapshotCache(userDefaults: defaults),
            defaults: defaults
        )
        self.layout = layout
        self.display = display
        self.limitsStore = limitsStore
        renaming = AccountRenameStore(accounts: accounts)
        self.usageHistory = usageHistory
        self.sessionSync = sessionSync
        self.sessionList = sessionList
        let accountKeys = AccountKeyStore(defaults: defaults)
        self.accountKeys = accountKeys
        let updateAccountKeys: @MainActor () -> Void = {
            Task {
                await accountKeys.update(
                    accounts.accounts, vault: accounts.credentialVault,
                    identities: limitsStore.snapshots.compactMapValues(\.signInIdentity))
            }
        }
        self.updateAccountKeys = updateAccountKeys
        limits = LimitsRefresher(
            limitsStore: limitsStore, layout: layout, usageHistory: usageHistory, quotaNotifications: quotaNotifications,
            defaults: defaults, afterPass: updateAccountKeys
        )
        signInReplacement = SignInReplacement(accounts: accounts, limitsStore: limitsStore, catalog: catalog) {
            accountKeys.forget($0.id)
            updateAccountKeys()
        }
        self.seats = SeatStore(controller: seats, keys: accountKeys, defaults: defaults, prepare: prepareSeats)
        self.link = link ?? LinkStore(defaults: defaults)
        self.updater = updater
        bridge = LinkBridge(container: self)
        accounts.didChange = { [weak self] in self?.syncAccounts() }
        accounts.didRemove = { catalog.codexClaims.forget($0) }
    }

    func start() {
        launchAtLogin.refreshStatusInBackground()
        commandLineTool.refreshStatusInBackground()
        Task { await sessionList.reload() }
        seats.start()
        updateAccountKeys()
        link.start(macID: accountKeys.macID)
        limits.start()
    }

    func stop() {
        limits.stop()
        link.stop()
        seats.stop()
        sessionSync.stop()
    }

    /// Refreshes the history unless a refresh finished a minute ago, and the limits likewise. Rereads the session list
    /// so the Sessions tab shows at once when chosen, and the apps' sign-ins.
    func panelDidOpen() {
        usageHistory.syncClock()
        Task { await usageHistory.refreshIfStale() }
        Task { await sessionList.reload() }
        updateAccountKeys()
        Task {
            await seats.refresh()
            await seats.capture()
        }
        limits.refreshIfStale()
    }

    func resetClaim(for cardID: String) -> ResetClaimService? {
        var expiries: [Date] = []
        if case .values(_, _, let dates)? = limitsStore.snapshots[cardID]?.line(label: ClaudeResetGrantStatus.lineLabel) {
            expiries = dates
        }
        return limitsStore.runtime(for: cardID)?.resetClaimService(expiries: expiries) { [limitsStore] in
            await limitsStore.refresh(cardID: cardID, force: true)
        }
    }

    /// An account added with an API key at a provider that also has a sign-in.
    func signsInWithKey(_ cardID: String) async -> Bool {
        guard let runtime = limitsStore.runtime(for: cardID), [.opencodeGo, .vercel].contains(runtime.account.kind),
              case .apiKey? = try? await runtime.signIn.loadCredential() else { return false }
        return true
    }

    /// Once the new sign-in reads usage, the sign-in sheet closes and the panel shows the Default Tab.
    func signInAgain(_ credential: AccountCredential, for cardID: String) async throws {
        try await signInReplacement.replace(with: credential, for: cardID)
        // The user can have closed the sheet and moved on while it was saved.
        guard !Task.isCancelled else { return }
        popover.showDashboard(on: .preferred(in: defaults))
    }

    // MARK: Quitting

    /// Starts no more token renewals. The task ends once those underway and the changes of the accounts are saved, or
    /// at `end`; nil if nothing is left to save.
    func stopRenewals(until end: ContinuousClock.Instant) -> Task<Void, Never>? {
        catalog.renewals.areAllowed = false
        let unsaved = limitsStore.signIns.filter { !$0.isSaved }
        guard !unsaved.isEmpty || accounts.isChanging else { return nil }
        return Task {
            _ = await RefreshDeadline.run(timeout: max(0, (end - .now) / .seconds(1))) { [accounts] in
                let saves = unsaved.map { signIn in Task { await signIn.finishSaving(until: end) } }
                for save in saves { await save.value }
                await accounts.finishChanges()
            }
        }
    }

    func resumeRenewals() { catalog.renewals.areAllowed = true }

    private func syncAccounts() {
        let registry = CardRegistry(accounts: accounts.accounts)
        layout.apply(registry: registry)
        if let id = popover.accountPageID, registry.card(id: id) == nil {
            withAnimation(Motion.navigation) { popover.accountPageID = nil }
        }
        for id in limitsStore.apply(accounts.accounts, registry: registry, makeRuntime: makeRuntime) {
            Task { await limitsStore.refresh(cardID: id, force: true) }
        }
        updateAccountKeys()
    }
}

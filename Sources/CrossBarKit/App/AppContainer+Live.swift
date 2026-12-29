import AppKit
import CrossBarAccounts
import CrossBarSeats
import CrossBarSessions
import CrossBarUsage

extension AppContainer {
    /// The app's container, and the only place that hands out this Mac's Keychain, home folder, settings, Antigravity
    /// folder and network. Only one copy of CrossBar `ownsData`: it moves the saved sign-ins of earlier versions and
    /// runs the server.
    static func live(ownsData: Bool, updater: (any AppUpdating)?) -> AppContainer {
        let defaults = UserDefaults.standard
        let home = FileManager.default.homeDirectoryForCurrentUser
        let http = URLSessionHTTPClient()
        let sessions = SessionCatalogSources.standard(environment: ProcessInfo.processInfo.environment, home: home)
        let rollouts = CodexRollouts(home: sessions.codexHome)
        return AppContainer(
            accounts: AccountStore(
                defaults: defaults, vault: KeychainCredentialVault(), acceptProfile: { try AntigravityCLI().accept($0) },
                removeProfile: { try AntigravityCLI().remove(profile: $0) }),
            defaults: defaults,
            http: http,
            antigravityUsage: { try await AntigravityCLI().usage(profile: $0) },
            logins: ProviderLogins(http: http, antigravityCLI: { AntigravityCLI() }),
            // The engine reads the real home's history and keeps its caches in Application Support.
            usageHistory: UsageHistoryStore(
                collector: UsageCollector(engine: .standard(), codexParents: rollouts.parents), defaults: defaults),
            seats: .live(codexCheck: CodexUsageClient(http: http).hasEnded),
            // The container waits for this before it first looks at the apps.
            prepareSeats: ownsData ? migrateSavedSignIns : {},
            sessionSync: sessionSync(home: home),
            sessionList: SessionListStore(catalog: SessionCatalog(
                sources: sessions,
                log: { AppLog.warn("sessions", $0) })),
            link: ownsData ? .live() : nil,
            updater: updater
        )
    }

    private static func sessionSync(home: URL) -> SessionSyncStore {
        let paths = SessionSyncPaths.standard(home: home)
        let engine = SessionSyncEngine(paths: paths, isClaudeRunning: {
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.anthropic.claudefordesktop").contains { !$0.isTerminated }
        })
        return SessionSyncStore(engine: engine, paths: paths)
    }

    /// Moves the saved sign-ins of earlier versions into the Keychain.
    @Sendable
    private static func migrateSavedSignIns() async {
        let report = await SignInMigration.live().run()
        if report.moved > 0 { AppLog.notice(.auth, "moved \(report.moved) saved sign-ins to the Keychain") }
        for reason in report.kept { AppLog.error(.auth, "a saved sign-in stays a file until the next launch: \(reason)") }
        if report.wasBusy { AppLog.warn(.auth, "saved sign-ins stay files until the next launch: an account change was running") }
    }
}

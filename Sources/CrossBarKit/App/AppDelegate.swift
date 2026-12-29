import AppKit
import CrossBarAccounts
import CrossBarSeats

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private let processStartedAt = ProcessInfo.processInfo.systemUptime
    private var container: AppContainer?
    private var statusItemController: StatusItemController?
    private var singleInstanceLock: SingleInstanceLock.Token?
    private var limitsRefreshListener: LimitsRefreshListener?
    private var seatsListener: SeatsListener?
    private var isWaitingToQuit = false
    private var resumingRenewals: Task<Void, Never>?
    /// Set by the app before launch finishes; nil in a development build.
    public static var updater: (any AppUpdating)?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        AppLog.bootstrap()
        URLCache.shared = URLCache(memoryCapacity: 0, diskCapacity: 0)
        if let bundleID = Bundle.main.bundleIdentifier {
            switch SingleInstanceLock.acquire(bundleIdentifier: bundleID) {
            case .acquired(let token):
                singleInstanceLock = token
            case .alreadyRunning:
                // Hand focus to the copy that owns the lock. Best-effort: LaunchServices can briefly keep
                // a just-terminated copy in its snapshot, so skip corpses, and the peer may not be
                // visible yet — the lock, not this handoff, decides who survives.
                let myPID = NSRunningApplication.current.processIdentifier
                NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                    .first { $0.processIdentifier != myPID && !$0.isTerminated && kill($0.processIdentifier, 0) == 0 }?
                    .activate()
                NSApp.terminate(nil)
                return
            case .failed(let message):
                AppLog.error(.lifecycle, "single-instance lock unavailable: \(message)")
            }
        }
        NSApp.disableRelaunchOnLogin()
        AppearanceSetting.applyCurrent()
        if singleInstanceLock != nil { AntigravityCLI().recoverInterruptedSignIns(keeping: AccountStore.storedProfileIDs(in: .standard)) }
        let container = AppContainer.live(ownsData: singleInstanceLock != nil, updater: Self.updater)
        self.container = container
        container.start()
        container.sessionSync.start()
        statusItemController = StatusItemController(container: container)
        if let bundleID = Bundle.main.bundleIdentifier, singleInstanceLock != nil {
            limitsRefreshListener = LimitsRefreshListener(bundleIdentifier: bundleID) { [weak container] ids in
                await container?.limits.refreshForRequest(accountIDs: ids)
            }
            let seats = container.seats
            seatsListener = SeatsListener(bundleIdentifier: bundleID) { await seats.answer($0) }
        }
        let launchDurationMS = Int((ProcessInfo.processInfo.systemUptime - processStartedAt) * 1_000)
        AppLog.info(.lifecycle, "launch to status item ready: \(launchDurationMS) ms")
    }

    /// Quit, a logout and Sparkle's restart after an update all ask here first.
    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let container else { return .terminateNow }
        guard !isWaitingToQuit else { return .terminateLater }
        resumingRenewals?.cancel()
        let reply = Self.terminateReply(for: container.seats, saving: { container.stopRenewals(until: $0) }) { [weak self] in
            self?.isWaitingToQuit = false
            self?.resumeRenewalsIfStillRunning()
            sender.reply(toApplicationShouldTerminate: true)
        }
        isWaitingToQuit = reply == .terminateLater
        if !isWaitingToQuit { resumeRenewalsIfStillRunning() }
        return reply
    }

    /// Nothing says that quitting was called off, but then CrossBar is still there a while after it agreed to quit.
    private func resumeRenewalsIfStillRunning() {
        resumingRenewals?.cancel()
        resumingRenewals = Task { [container] in
            guard (try? await Task.sleep(for: .seconds(5))) != nil else { return }
            container?.resumeRenewals()
        }
    }

    /// A change of an app's account ends before CrossBar does, and so does what `saving` starts to save until the time
    /// it's given: the renewed sign-ins and the changes of CrossBar's accounts. `quit` then lets it go.
    static func terminateReply(
        for seats: SeatStore, timeout: Duration = .seconds(10),
        saving: @escaping @MainActor (_ end: ContinuousClock.Instant) -> Task<Void, Never>?, quit: @escaping @MainActor () -> Void
    ) -> NSApplication.TerminateReply {
        /// Either can start while the other is waited for, so this ends once nothing of both is left.
        @MainActor func finish(_ saves: Task<Void, Never>?, until end: ContinuousClock.Instant) {
            Task {
                await saves?.value
                while ContinuousClock.now < end, let more = saving(end) { await more.value }
                if !seats.holdQuit(until: { finish(nil, until: .now + timeout) }) { quit() }
            }
        }
        let end = ContinuousClock.now + timeout
        let saves = saving(end)
        if seats.holdQuit(until: { finish(saves, until: .now + timeout) }) { return .terminateLater }
        guard saves != nil else { return .terminateNow }
        finish(saves, until: end)
        return .terminateLater
    }

    public func applicationWillTerminate(_ notification: Notification) {
        limitsRefreshListener?.stop()
        seatsListener?.stop()
        container?.stop()
    }
}

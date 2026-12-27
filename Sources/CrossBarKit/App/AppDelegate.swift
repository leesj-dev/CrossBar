import AppKit
import CrossBarSeats

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private let processStartedAt = ProcessInfo.processInfo.systemUptime
    private var container: AppContainer?
    private var statusItemController: StatusItemController?
    private var singleInstanceLock: SingleInstanceLock.Token?
    private var limitsRefreshListener: LimitsRefreshListener?
    private var seatsListener: SeatsListener?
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
        if singleInstanceLock != nil { AntigravityCLI().recoverInterruptedSignIns(defaults: .standard) }
        let container = AppContainer(
            usageHistory: AppContainer.makeStandardUsageHistory(),
            seats: .live(codexCheck: CodexUsageClient(http: URLSessionHTTPClient()).hasEnded),
            // The container waits for this before it first looks at the apps.
            prepareSeats: singleInstanceLock != nil ? AppContainer.migrateSavedSignIns : {},
            // One copy of CrossBar runs the server, because its data has one owner.
            link: singleInstanceLock != nil ? .live() : nil,
            updater: Self.updater
        )
        self.container = container
        container.startRefreshing()
        container.sessionSync.start()
        statusItemController = StatusItemController(container: container)
        if let bundleID = Bundle.main.bundleIdentifier, singleInstanceLock != nil {
            limitsRefreshListener = LimitsRefreshListener(bundleIdentifier: bundleID) { [weak container] ids in
                await container?.refreshForRequest(accountIDs: ids)
            }
            let seats = container.seats
            seatsListener = SeatsListener(bundleIdentifier: bundleID) { await seats.answer($0) }
        }
        let launchDurationMS = Int((ProcessInfo.processInfo.systemUptime - processStartedAt) * 1_000)
        AppLog.info(.lifecycle, "launch to status item ready: \(launchDurationMS) ms")
    }

    /// Quit, a logout and Sparkle's restart after an update all ask here first.
    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Self.terminateReply(for: container?.seats) { sender.reply(toApplicationShouldTerminate: true) }
    }

    /// A change of an app's account ends before CrossBar does; `quit` then lets it go.
    static func terminateReply(for seats: SeatStore?, quit: @escaping @MainActor () -> Void) -> NSApplication.TerminateReply {
        seats?.holdQuit(until: quit) == true ? .terminateLater : .terminateNow
    }

    public func applicationWillTerminate(_ notification: Notification) {
        limitsRefreshListener?.stop()
        seatsListener?.stop()
        container?.link.stop()
        container?.seats.stop()
        container?.sessionSync.stop()
    }
}

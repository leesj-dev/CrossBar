import CrossBarSessions
import Foundation
import Observation

/// Keeps the Claude Desktop session folders of all accounts in agreement: watches them, runs a pass once a
/// minute as well, and turns each pass's summary into one status for the screen.
@MainActor
@Observable
final class SessionSyncStore {
    enum SyncStatus: Equatable {
        case normal(lastChange: Date?)
        case paused
        /// The session folders do not look the way this version expects, so nothing was changed.
        case unrecognized(String)
        /// Sessions disappeared in bulk; they wait for Delete or Restore.
        case needsConfirmation(count: Int)
    }

    static let pausedKey = "crossbar.sessionSync.paused"

    private(set) var status: SyncStatus
    /// Passes asked for and not finished yet, the running one included.
    private var pending = 0
    /// True from the start of a pass until the last waiting one finishes, whoever asked for it.
    var isRunning: Bool { pending > 0 }

    var isPaused: Bool {
        didSet {
            guard isPaused != oldValue else { return }
            defaults.set(isPaused, forKey: Self.pausedKey)
            if isPaused {
                status = .paused
            } else {
                // The status stays as it was until the pass this triggers has looked at the folders.
                Task { await runNow() }
            }
        }
    }

    @ObservationIgnored private let engine: SessionSyncEngine
    @ObservationIgnored private let sessionsRoot: URL
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let interval: Duration
    @ObservationIgnored private let debounce: Duration
    @ObservationIgnored private var lastChange: Date?
    @ObservationIgnored private var watcher: DirectoryWatcher?
    @ObservationIgnored private var periodicTask: Task<Void, Never>?
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    /// The last pass asked for; the next one starts after it.
    @ObservationIgnored private var lastPass: Task<Void, Never>?

    init(engine: SessionSyncEngine, sessionsRoot: URL, defaults: UserDefaults = .standard,
         // The watcher reports changes as they happen; the periodic pass only covers what it cannot see
         // (a folder that did not exist when watching began), so it need not run often.
         interval: Duration = .seconds(60), debounce: Duration = .seconds(1)) {
        self.engine = engine
        self.sessionsRoot = sessionsRoot
        self.defaults = defaults
        self.interval = interval
        self.debounce = debounce
        let paused = defaults.bool(forKey: Self.pausedKey)
        isPaused = paused
        status = paused ? .paused : .normal(lastChange: nil)
    }

    /// Starts watching and the periodic pass, which also makes the first pass now. A second call does nothing.
    func start() {
        guard watcher == nil else { return }
        // The callback runs on the FSEvents queue.
        let watcher = DirectoryWatcher(url: sessionsRoot, latency: 0.5) { [weak self] in
            Task { @MainActor in self?.folderChanged() }
        }
        self.watcher = watcher
        watcher.start()
        periodicTask = Task { [weak self, interval] in
            while !Task.isCancelled {
                await self?.runNow()
                try? await Task.sleep(for: interval)
            }
        }
    }

    /// The FSEvents stream keeps its watcher alive, so only an explicit stop ends it.
    func stop() {
        watcher?.stop()
        watcher = nil
        periodicTask?.cancel()
        periodicTask = nil
        debounceTask?.cancel()
        debounceTask = nil
    }

    /// A burst of notifications becomes one pass: the first one schedules it and the rest join it.
    private func folderChanged() {
        guard watcher != nil, debounceTask == nil else { return }
        debounceTask = Task { [weak self, debounce] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled, let self else { return }
            self.debounceTask = nil
            await self.runNow()
        }
    }

    /// Runs a pass after any already asked for, and returns when it has finished, so a caller that needs the
    /// folders in agreement (a switch with Claude closed) can wait for it. A pass that is still waiting when
    /// Pause is turned on does not run.
    func runNow(heldResolution: HeldResolution? = nil) async {
        guard !isPaused else { return }
        let previous = lastPass
        pending += 1
        let pass = Task {
            await previous?.value
            if !isPaused { apply(await engine.runPass(heldResolution: heldResolution)) }
            pending -= 1
        }
        lastPass = pass
        await pass.value
    }

    private func apply(_ summary: SyncPassSummary) {
        // Nothing was looked at, so a pending confirmation or an unrecognized layout stays on screen.
        if summary.skipped {
            AppLog.warn("session-sync", "Pass skipped: \(summary.notes.joined(separator: "; "))")
            return
        }
        lastChange = summary.lastChange ?? lastChange
        if isPaused {
            status = .paused
        } else if let abort = summary.abort {
            status = .unrecognized(abort)
        } else if !summary.held.isEmpty {
            status = .needsConfirmation(count: Set(summary.held.values.joined()).count)
        } else {
            status = .normal(lastChange: lastChange)
        }
    }
}

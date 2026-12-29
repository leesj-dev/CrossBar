import CrossBarAccounts
import CrossBarSessions
import Foundation
import Observation

/// Keeps the Claude Desktop session folders of all accounts in agreement: watches them, runs a pass once a
/// minute as well, and turns each pass's summary into one status for the screen.
@MainActor
@Observable
final class SessionSyncStore {
    enum SyncStatus: Equatable {
        case normal
        /// A newer version saved the sync state, so nothing was changed.
        case needsUpdate
        /// The pass could not go on, so nothing was changed.
        case stopped(String)
        /// Sessions disappeared in bulk; they wait for Delete or Restore.
        case needsConfirmation(count: Int)
    }

    /// Where one account's session folder stands. A folder in agreement has none.
    enum FolderState: Equatable {
        /// A pass is copying this many records into the folder.
        case syncing(count: Int)
        /// Claude holds the folder open, so this many records wait until it quits or switches accounts.
        case waiting(count: Int)
    }

    private(set) var held: [String: [String]] = [:]
    /// When the user was first asked about exactly these, in milliseconds.
    private(set) var heldSince = 0.0
    private(set) var status = SyncStatus.normal
    /// By folder key (`account/org`, the Claude login's identity).
    private(set) var folderStates: [String: FolderState] = [:]
    /// Passes asked for and not finished yet, the running one included.
    private var pending = 0
    /// True from the start of a pass until the last waiting one finishes, whoever asked for it.
    var isRunning: Bool { pending > 0 }

    @ObservationIgnored private let engine: SessionSyncEngine
    @ObservationIgnored private let paths: SessionSyncPaths
    @ObservationIgnored private let interval: Duration
    @ObservationIgnored private let debounce: Duration
    @ObservationIgnored private var watcher: DirectoryWatcher?
    @ObservationIgnored private var apiWatcher: DirectoryWatcher?
    @ObservationIgnored private var markWatcher: DirectoryWatcher?
    @ObservationIgnored private var markTask: Task<Void, Never>?
    @ObservationIgnored private var periodicTask: Task<Void, Never>?
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    /// The last pass asked for; the next one starts after it.
    @ObservationIgnored private var lastPass: Task<Void, Never>?
    /// Counts passes, so a plan that arrives after its pass has finished is dropped.
    @ObservationIgnored private var passNumber = 0
    @ObservationIgnored private var finishedPass = 0
    @ObservationIgnored private var syncingSince: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var settleTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private let minimumSyncingDisplay: Duration
    @ObservationIgnored private let log: (String) -> Void
    /// What the last pass reported, so a failure that repeats every minute is logged once.
    @ObservationIgnored private var lastReport: [String] = []

    init(engine: SessionSyncEngine, paths: SessionSyncPaths,
         // The watcher reports changes as they happen; the periodic pass only covers what it cannot see
         // (a folder that did not exist when watching began), so it need not run often.
         interval: Duration = .seconds(60), debounce: Duration = .seconds(1),
         // A pass that copies a few records ends in milliseconds; holding the mark this long keeps it from flickering.
         minimumSyncingDisplay: Duration = .milliseconds(800),
         log: @escaping (String) -> Void = { AppLog.warn("session-sync", $0) }) {
        self.engine = engine
        self.paths = paths
        self.interval = interval
        self.debounce = debounce
        self.minimumSyncingDisplay = minimumSyncingDisplay
        self.log = log
    }

    /// Starts watching and the periodic pass, which also makes the first pass now. A second call does nothing.
    func start() {
        guard watcher == nil else { return }
        // The callback runs on the FSEvents queue.
        let onChange: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.folderChanged() }
        }
        let watcher = DirectoryWatcher(url: paths.sessionsRoot, latency: 0.5, onChange: onChange)
        self.watcher = watcher
        watcher.start()
        apiWatcher = paths.apiSessionsRoot.map { DirectoryWatcher(url: $0, latency: 0.5, onChange: onChange) }
        apiWatcher?.start()
        if let localStorage = paths.localStorage {
            // Claude empties this when the account changes, so a mark is read soon after it is made.
            let marks = DirectoryWatcher(url: localStorage, latency: 0.5) { [weak self] in
                Task { @MainActor in self?.storageChanged() }
            }
            markWatcher = marks
            marks.start()
        }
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
        apiWatcher?.stop()
        apiWatcher = nil
        markWatcher?.stop()
        markWatcher = nil
        markTask?.cancel()
        markTask = nil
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
            debounceTask = nil
            await runNow()
        }
    }

    /// The storage changes far more often than a session is marked, so only a new mark costs a pass.
    private func storageChanged() {
        guard markWatcher != nil, markTask == nil else { return }
        markTask = Task { [weak self, debounce] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled, let self else { return }
            markTask = nil
            if await engine.noteAcknowledgements() { await runNow() }
        }
    }

    /// Runs a pass after any already asked for, and returns when it has finished, so a caller that needs the
    /// folders in agreement (a switch with Claude closed) can wait for it.
    func runNow(heldResolution: HeldResolution? = nil) async {
        let previous = lastPass
        pending += 1
        let pass = Task {
            await previous?.value
            passNumber += 1
            let number = passNumber
            let summary = await engine.runPass(heldResolution: heldResolution) { [weak self] planned in
                Task { @MainActor in self?.planned(planned, pass: number) }
            }
            finishedPass = number
            apply(summary)
            pending -= 1
        }
        lastPass = pass
        await pass.value
    }

    /// All accounts at once, for the mark beside the Claude heading: copying wins over waiting.
    enum Overall: Equatable {
        case syncing(count: Int, accounts: Int)
        case waiting(count: Int)
    }

    var overall: Overall? {
        var syncing = 0, accounts = 0, waiting = 0
        for state in folderStates.values {
            switch state {
            case .syncing(let count): syncing += count; accounts += 1
            case .waiting(let count): waiting += count
            }
        }
        if accounts > 0 { return .syncing(count: syncing, accounts: accounts) }
        return waiting > 0 ? .waiting(count: waiting) : nil
    }

    /// How many accounts a pass is copying sessions into right now.
    var syncingFolderCount: Int {
        folderStates.values.count { if case .syncing = $0 { true } else { false } }
    }

    private func planned(_ progress: [String: FolderSyncProgress], pass: Int) {
        guard pass > finishedPass else { return }
        let now = ContinuousClock.now
        for (key, folder) in progress where folder.pending > 0 {
            settleTasks.removeValue(forKey: key)?.cancel()
            if syncingSince[key] == nil { syncingSince[key] = now }
            folderStates[key] = .syncing(count: folder.pending)
        }
    }

    /// After a pass: a folder still behind waits, and one that was syncing stays marked for a moment so
    /// a quick pass is still seen.
    private func settleFolderStates(_ progress: [String: FolderSyncProgress]) {
        var next: [String: FolderState] = [:]
        for (key, folder) in progress where folder.deferred > 0 {
            next[key] = .waiting(count: folder.deferred)
        }
        for (key, state) in folderStates where next[key] == nil {
            guard case .syncing = state, let since = syncingSince[key] else { continue }
            let remaining = minimumSyncingDisplay - (ContinuousClock.now - since)
            guard remaining > .zero else { continue }
            next[key] = state
            settleTasks[key]?.cancel()
            settleTasks[key] = Task { [weak self] in
                try? await Task.sleep(for: remaining)
                guard !Task.isCancelled, let self else { return }
                self.settleTasks[key] = nil
                self.syncingSince[key] = nil
                if case .syncing = self.folderStates[key] { self.folderStates[key] = nil }
            }
        }
        for key in syncingSince.keys where settleTasks[key] == nil { syncingSince[key] = nil }
        folderStates = next
    }

    private func clearFolderStates() {
        for task in settleTasks.values { task.cancel() }
        settleTasks = [:]
        syncingSince = [:]
        folderStates = [:]
    }

    private func apply(_ summary: SyncPassSummary) {
        // Nothing was looked at, so a pending confirmation or a stopped sync stays on screen.
        if summary.skipped {
            AppLog.warn("session-sync", "Pass skipped: \(summary.notes.joined(separator: "; "))")
            return
        }
        let report = summary.errors + summary.notes
        if report != lastReport {
            report.forEach(log)
            lastReport = report
        }
        if held != summary.held { (held, heldSince) = (summary.held, Date().timeIntervalSince1970 * 1000) }
        if summary.abort != nil {
            clearFolderStates()
        } else {
            settleFolderStates(summary.folderProgress)
        }
        if let abort = summary.abort {
            status = summary.needsUpdate ? .needsUpdate : .stopped(abort)
        } else if !summary.held.isEmpty {
            status = .needsConfirmation(count: Set(summary.held.values.joined()).count)
        } else {
            status = .normal
        }
    }
}

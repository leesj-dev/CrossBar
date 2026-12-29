import Darwin
import Foundation

/// What one account folder still has to take from the others.
public struct FolderSyncProgress: Equatable, Sendable {
    /// Records to copy, overwrite, or move to the trash in this pass.
    public var pending: Int = 0
    /// Records left alone because Claude holds the folder open; they wait for a later pass.
    public var deferred: Int = 0

    /// Per folder, counting session records only: rewriting the archive index is not a session.
    static func tally(_ actions: [SyncAction], deferred: [SyncAction]) -> [String: FolderSyncProgress] {
        var result: [String: FolderSyncProgress] = [:]
        for action in actions where !action.isHint { result[action.folder, default: .init()].pending += 1 }
        for action in deferred where !action.isHint { result[action.folder, default: .init()].deferred += 1 }
        return result
    }
}

public struct SyncPassSummary: Equatable, Sendable {
    public var abort: String?
    /// The pass stopped because a newer version saved the sync state.
    public var needsUpdate = false
    var changed: Int = 0
    var deferred: Int = 0
    public var held: [String: [String]] = [:]
    public var notes: [String] = []
    public var errors: [String] = []
    var backup: String?
    var running: Bool = false
    var folders: Int = 0
    var sessions: Int = 0
    var lastChange: Date?
    /// The pass did not run (another CrossBar holds the lock, or it could not be taken); nothing was looked at.
    /// `notes` says which.
    public var skipped: Bool = false
    /// After the pass: the folders that still lack something, by folder key. A folder in agreement is absent.
    public var folderProgress: [String: FolderSyncProgress] = [:]
}

/// One full pass at a time: looks at every account folder, decides, and makes them agree.
/// The pass lock stays held across both checks of whether Claude is running.
public actor SessionSyncEngine {
    private let paths: SessionSyncPaths
    private let isClaudeRunning: @Sendable () async -> Bool
    private let now: @Sendable () -> Date
    static let reliefAfterParsing = 50
    /// What the last pass read, so a pass reads only the record files that changed since.
    private var scanCache = SessionScanCache()
    private var apiScanCache = SessionScanCache()
    /// Marked-completed times read from Claude that no pass has stored yet: Claude may drop them first.
    private var seenAcknowledgements: [String: Double] = [:]

    public init(paths: SessionSyncPaths, isClaudeRunning: @escaping @Sendable () async -> Bool,
                now: @escaping @Sendable () -> Date = Date.init) {
        self.paths = paths; self.isClaudeRunning = isClaudeRunning; self.now = now
    }

    /// ISO 8601 UTC with `:` and `.` replaced by `-`, safe as a folder name.
    static func stamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date).replacingOccurrences(of: ":", with: "-").replacingOccurrences(of: ".", with: "-")
    }

    private static func date(_ ms: Double?) -> Date? { ms.map { Date(timeIntervalSince1970: $0 / 1000) } }

    /// An exclusive lock on `session-sync/lock`, so two CrossBar processes (an installed copy and a dev
    /// build) never run passes on the same folders. Unlike the original tool's pid file, `flock` is released
    /// by the system when the holder exits or crashes, so there is no stale-lock handling to port.
    private struct PassLock {
        let descriptor: Int32

        enum Outcome { case held(PassLock), busy, failed(String) }

        static func acquire(_ file: URL) -> Outcome {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let descriptor = open(file.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { return .failed(String(cString: strerror(errno))) }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                let busy = errno == EWOULDBLOCK
                let reason = String(cString: strerror(errno))
                close(descriptor)
                return busy ? .busy : .failed(reason)
            }
            return .held(PassLock(descriptor: descriptor))
        }

        func release() {
            flock(descriptor, LOCK_UN)
            close(descriptor)
        }
    }

    /// Reads what Claude has marked as completed, without a pass. True when there is something new, which
    /// the next pass writes into the records.
    public func noteAcknowledgements() -> Bool {
        guard let directory = paths.localStorage else { return false }
        var new = false
        for (id, at) in ClaudeAcknowledgements.read(directory) where seenAcknowledgements[id] != at {
            seenAcknowledgements[id] = at
            new = true
        }
        return new
    }

    private func scanAll() throws -> SessionScan {
        var scan = try SessionScanner.scan(root: paths.sessionsRoot, cache: &scanCache)
        guard let root = paths.apiSessionsRoot else { return scan }
        let api = try SessionScanner.scan(root: root, usesAPIKey: true, cache: &apiScanCache)
        scan.folders += api.folders
        scan.fileCount += api.fileCount
        scan.validCount += api.validCount
        scan.parsedCount += api.parsedCount
        return scan
    }

    /// `onPlan` hears, once the pass has decided and before it writes anything, what each folder is about to
    /// take, so a screen can show which accounts are catching up while the copies run. It is not called when
    /// the pass stops before deciding.
    public func runPass(heldResolution: HeldResolution? = nil,
                        onPlan: (@Sendable ([String: FolderSyncProgress]) -> Void)? = nil) async -> SyncPassSummary {
        let lock: PassLock
        switch PassLock.acquire(paths.lockFile) {
        case .held(let held): lock = held
        case .busy: return SyncPassSummary(notes: ["another CrossBar is syncing"], skipped: true)
        case .failed(let reason): return SyncPassSummary(notes: ["could not open the session sync lock: \(reason)"], skipped: true)
        }
        defer { lock.release() }
        let running = await isClaudeRunning()
        let at = now()
        let atMs = (at.timeIntervalSince1970 * 1000).rounded()
        var summary = SyncPassSummary(running: running)

        let scanned: SessionScan
        let state: SyncState
        do {
            scanned = try scanAll()
            state = try SyncState.load(paths)
        } catch {
            summary.needsUpdate = error is SyncState.NewerState
            summary.abort = "could not read the session folders: \(error.localizedDescription)"
            return summary
        }
        summary.lastChange = Self.date(state.lastChange)
        _ = noteAcknowledgements()
        // Marks for sessions no folder holds any more are dropped.
        let present = Set(scanned.folders.flatMap { $0.records.keys })
        var marks = state.acknowledged ?? [:]
        marks.merge(seenAcknowledgements) { _, latest in latest }
        if !present.isEmpty { marks = marks.filter { present.contains($0.key) } }
        var remembered = state
        remembered.acknowledged = marks.isEmpty ? nil : marks
        // Reading many records (the first pass reads all of them, hundreds of megabytes) leaves the freed
        // pages with the process; hand them back so an idle menu bar app does not keep that peak.
        if scanned.parsedCount >= Self.reliefAfterParsing { malloc_zone_pressure_relief(nil, 0) }

        var guarded = ActiveFolder.protectedKeys(running: running, paths: paths, folders: scanned.folders)
        var plan = SyncPlanner.plan(folders: scanned.folders, state: remembered, protectedKeys: guarded,
                                    now: atMs, heldResolution: heldResolution)
        summary.deferred = plan.deferred.count
        summary.held = plan.held
        summary.notes = plan.notes
        summary.folders = scanned.folders.count
        summary.sessions = Set(scanned.folders.flatMap { $0.records.keys }).count
        if let abort = plan.abort {
            summary.abort = abort
            return summary
        }
        onPlan?(FolderSyncProgress.tally(plan.actions, deferred: plan.deferred))

        let stamp = Self.stamp(at)
        var firstBackup = state.firstBackup
        var lists = state.lists ?? [:]
        var listsWritten = 0
        // Claude runs the scheduled tasks of the folder it is on, and with an API key each run is billed. So the
        // lists are shared by the subscription accounts only.
        let listFolders = scanned.folders.filter { !$0.usesAPIKey }
        var needsBackup = firstBackup == nil && !plan.actions.isEmpty
        if firstBackup == nil, !needsBackup {
            for list in SyncedList.all {
                let outcome = ListSync.run(list, folders: listFolders, memory: lists[list.path] ?? ListMemory(),
                                           protectedKeys: guarded, paths: paths, stamp: stamp, backedUp: false)
                if outcome.needsBackup { needsBackup = true; break }
                lists[list.path] = outcome.memory
            }
        }
        if needsBackup {
            do {
                try SyncApplier.takeBackup(paths, name: stamp)
            } catch {
                summary.abort = "could not back up the session folders: \(error.localizedDescription)"
                return summary
            }
            firstBackup = stamp
            summary.backup = stamp
            lists = state.lists ?? [:]
        }
        // Reading everything takes a while, and Claude may have been opened meanwhile. Without a backup nothing is
        // written below.
        if firstBackup != nil {
            summary.running = await isClaudeRunning()
            let current = ActiveFolder.protectedKeys(running: summary.running, paths: paths, folders: scanned.folders)
            if current != guarded {
                guarded = current
                plan = SyncPlanner.plan(folders: scanned.folders, state: remembered, protectedKeys: guarded,
                                        now: atMs, heldResolution: heldResolution)
                summary.deferred = plan.deferred.count
                summary.held = plan.held
                summary.notes = plan.notes
            }
        }
        let results = plan.actions.isEmpty
            ? SyncResults()
            : SyncApplier.apply(plan.actions, scan: scanned, paths: paths, stamp: stamp)
        summary.changed = results.done.count
        // An action that failed or was skipped is retried by the next pass, so it still counts as pending.
        let unfinished = results.errors.map(\.action) + results.skipped.map(\.action)
        summary.folderProgress = FolderSyncProgress.tally(unfinished, deferred: plan.deferred)
        summary.errors = results.errors.map { "\(Self.name($0.action)) \($0.action.folder)/\(Self.id($0.action)): \($0.error)" }
        summary.notes += results.skipped.map { "\(Self.name($0.action)) \($0.action.folder)/\(Self.id($0.action)) skipped: \($0.reason)" }

        for list in SyncedList.all where firstBackup != nil {
            let outcome = ListSync.run(list, folders: listFolders, memory: lists[list.path] ?? ListMemory(),
                                       protectedKeys: guarded, paths: paths, stamp: stamp)
            lists[list.path] = outcome.memory
            listsWritten += outcome.written
            summary.errors += outcome.errors
        }
        summary.changed += listsWritten

        // What each folder held at scan time, adjusted by what we ourselves did. Anything the app
        // removes after the scan is then still "known" and is seen as a deletion next pass.
        var known: [String: [String]] = [:]
        for f in scanned.folders {
            var ids = Set(f.records.keys).union(f.invalid.keys)
            for action in results.done where action.folder == f.key {
                if case .create(_, let id, _, _) = action { ids.insert(id) }
                if case .trash(_, let id) = action { ids.remove(id) }
            }
            known[f.key] = ids.sorted()
        }
        let next = SyncState(
            version: 1, known: known, tombstones: plan.tombstones, held: plan.held, firstBackup: firstBackup,
            lastChange: results.done.isEmpty && listsWritten == 0 ? state.lastChange : atMs,
            archive: ArchiveMemory(consensus: plan.archived, folders: Self.archivedAfter(scanned, results.done)),
            acknowledged: remembered.acknowledged, lists: lists)
        if next != state {
            do {
                try next.save(paths)
                summary.lastChange = Self.date(next.lastChange)
            } catch {
                // Not stored, so the stored value (set above) is still the truth.
                summary.errors.append("state: \(error.localizedDescription)")
            }
        } else {
            summary.lastChange = Self.date(next.lastChange)
        }
        return summary
    }

    /// The archive flag each folder holds after this pass: what the scan saw, adjusted by our own writes.
    private static func archivedAfter(_ scanned: SessionScan, _ done: [SyncAction]) -> [String: [String]] {
        let byKey = Dictionary(scanned.folders.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        var folders: [String: [String]] = [:]
        for f in scanned.folders {
            var ids = Set(f.records.filter { $0.value.isArchived }.keys)
            for action in done where action.folder == f.key {
                guard let after = action.archivedAfter(byKey) else { continue }
                if after.isArchived { ids.insert(after.id) } else { ids.remove(after.id) }
            }
            folders[f.key] = ids.sorted()
        }
        return folders
    }

    private static func name(_ action: SyncAction) -> String {
        switch action {
        case .create: "create"
        case .overwrite: "overwrite"
        case .trash: "trash"
        case .hint: "hint"
        }
    }

    private static func id(_ action: SyncAction) -> String {
        switch action {
        case .create(_, let id, _, _), .overwrite(_, let id, _, _), .trash(_, let id): id
        case .hint: SessionScanner.hintFile
        }
    }
}

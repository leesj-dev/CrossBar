import Darwin
import Foundation

public struct SyncPassSummary: Equatable, Sendable {
    public var abort: String?
    public var changed: Int
    public var deferred: Int
    public var held: [String: [String]]
    public var notes: [String]
    public var errors: [String]
    public var backup: String?
    public var running: Bool
    public var folders: Int
    public var sessions: Int
    public var lastChange: Date?
    /// The pass did not run (another CrossBar holds the lock, or it could not be taken); nothing was looked at.
    /// `notes` says which.
    public var skipped: Bool

    public init(abort: String? = nil, changed: Int = 0, deferred: Int = 0, held: [String: [String]] = [:],
                notes: [String] = [], errors: [String] = [], backup: String? = nil, running: Bool = false,
                folders: Int = 0, sessions: Int = 0, lastChange: Date? = nil, skipped: Bool = false) {
        self.abort = abort; self.changed = changed; self.deferred = deferred; self.held = held
        self.notes = notes; self.errors = errors; self.backup = backup; self.running = running
        self.folders = folders; self.sessions = sessions; self.lastChange = lastChange; self.skipped = skipped
    }
}

/// One full pass at a time: looks at every account folder, decides, and makes them agree.
/// Being an actor with no suspension point between reading and writing (other than the first
/// `isClaudeRunning` call) is what keeps two passes from interleaving.
public actor SessionSyncEngine {
    private let paths: SessionSyncPaths
    private let isClaudeRunning: @Sendable () async -> Bool
    private let now: @Sendable () -> Date
    static let reliefAfterParsing = 50
    /// What the last pass read, so a pass reads only the record files that changed since.
    private var scanCache = SessionScanCache()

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
            let descriptor = open(file.path, O_RDWR | O_CREAT, 0o600)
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

    public func runPass(heldResolution: HeldResolution? = nil) async -> SyncPassSummary {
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
            scanned = try SessionScanner.scan(root: paths.sessionsRoot, cache: &scanCache)
            state = try SyncState.load(paths)
        } catch {
            summary.abort = "could not read the session folders: \(error.localizedDescription)"
            return summary
        }
        summary.lastChange = Self.date(state.lastChange)
        // Reading many records (the first pass reads all of them, hundreds of megabytes) leaves the freed
        // pages with the process; hand them back so an idle menu bar app does not keep that peak.
        if scanned.parsedCount >= Self.reliefAfterParsing { malloc_zone_pressure_relief(nil, 0) }

        let keys = scanned.folders.map(\.key)
        let active = running ? ClaudeLog.currentIdentity(log: paths.mainLog) : nil
        let guarded = ActiveFolder.protectedKeys(running: running, active: active, folderKeys: keys)
        let plan = SyncPlanner.plan(folders: scanned.folders, state: state, protectedKeys: guarded,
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

        let stamp = Self.stamp(at)
        var firstBackup = state.firstBackup
        if !plan.actions.isEmpty, firstBackup == nil {
            do {
                try SyncApplier.takeBackup(paths, name: stamp)
            } catch {
                summary.abort = "could not back up the session folders: \(error.localizedDescription)"
                return summary
            }
            firstBackup = stamp
            summary.backup = stamp
        }
        let results = plan.actions.isEmpty
            ? SyncResults()
            : SyncApplier.apply(plan.actions, scan: scanned, paths: paths, stamp: stamp)
        summary.changed = results.done.count
        summary.errors = results.errors.map { "\(Self.name($0.action)) \($0.action.folder)/\(Self.id($0.action)): \($0.error)" }
        summary.notes += results.skipped.map { "\(Self.name($0.action)) \($0.action.folder)/\(Self.id($0.action)) skipped: \($0.reason)" }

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
            lastChange: results.done.isEmpty ? state.lastChange : atMs,
            archive: ArchiveMemory(consensus: plan.archived, folders: Self.archivedAfter(scanned, results.done)))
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
                switch action {
                case .hint: continue
                case .trash(_, let id): ids.remove(id)
                case .create(_, let id, let from, let flag), .overwrite(_, let id, let from, let flag):
                    if flag ?? byKey[from]?.records[id]?.isArchived ?? false { ids.insert(id) } else { ids.remove(id) }
                }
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

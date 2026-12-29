import Foundation

struct SyncResults: Sendable {
    var done: [SyncAction] = []
    var skipped: [(action: SyncAction, reason: String)] = []
    var errors: [(action: SyncAction, error: String)] = []
}

enum SyncApplier {
    private struct Failure: Error { var message: String }
    /// The temporary file could not be created.
    private struct StagingFailed: LocalizedError {
        var errorDescription: String? { CocoaError(.fileWriteUnknown).localizedDescription }
    }

    /// Applies the actions one by one; a failure or a skip on one never stops the rest.
    static func apply(_ actions: [SyncAction], scan: SessionScan, paths: SessionSyncPaths, stamp: String) -> SyncResults {
        let byKey = Dictionary(scan.folders.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        var results = SyncResults()
        for var action in actions {
            if case .hint(let key, let ids) = action, let folder = byKey[key] {
                // The list was planned as if every write before it succeeded.
                let unwritten = (results.skipped.map(\.action) + results.errors.map(\.action)).filter { $0.folder == key }
                let want = corrected(ids, for: unwritten, folder)
                if want == folder.hint.ids { continue }
                action = .hint(folder: key, ids: want)
            }
            do {
                if let reason = try applyOne(action, byKey: byKey, paths: paths, stamp: stamp) {
                    results.skipped.append((action, reason))
                } else {
                    results.done.append(action)
                }
            } catch {
                results.errors.append((action, describe(error)))
            }
        }
        return results
    }

    /// `ids` with each session whose write did not happen listed as its record is now, which another program may
    /// have written. One that can't be read stays as the list has it.
    private static func corrected(_ ids: [String], for unwritten: [SyncAction], _ folder: SessionFolder) -> [String] {
        var want = Set(ids)
        for action in unwritten {
            switch action {
            case .create(_, let id, _, _), .overwrite(_, let id, _, _), .trash(_, let id):
                if isArchived(id, in: folder) ?? folder.hint.ids.contains(id) { want.insert(id) } else { want.remove(id) }
            case .hint: break
            }
        }
        return want.sorted()
    }

    private static func isArchived(_ id: String, in folder: SessionFolder) -> Bool? {
        let target = folder.dir.appendingPathComponent("\(id).json")
        do {
            guard let st = try lstat(target) else { return false }
            guard case .record(let record) = SessionScanner.parseRecord(path: target.path, id: id, st: st) else { return nil }
            return record.isArchived
        } catch {
            return nil
        }
    }

    /// Copies the whole sessions folder to `backups/<name>`, keeping file times; an existing backup is never overwritten.
    static func takeBackup(_ paths: SessionSyncPaths, name: String) throws {
        let dest = paths.backupsDir.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: paths.backupsDir, withIntermediateDirectories: true)
        let copies = [(paths.sessionsRoot, dest)]
            + (paths.apiSessionsRoot.map { [($0, paths.backupsDir.appendingPathComponent("\(name)-Claude-3p", isDirectory: true))] } ?? [])
        if copies.contains(where: { FileManager.default.fileExists(atPath: $0.1.path) }) {
            throw POSIXError(.EEXIST)
        }
        for (root, copy) in copies where FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.copyItem(at: root, to: copy)
        }
    }

    // MARK: - one action

    static func applyOne(_ action: SyncAction, byKey: [String: SessionFolder], paths: SessionSyncPaths,
                         stamp: String, afterStaging: () throws -> Void = {}) throws -> String? {
        guard let folder = byKey[action.folder] else { throw Failure(message: "unknown folder") }
        switch action {
        case .hint(_, let ids):
            let target = folder.dir.appendingPathComponent(SessionScanner.hintFile)
            guard try lstat(target) != nil else { return "vanished-since-scan" }
            let list = try JSONSerialization.data(withJSONObject: ids)
            let body = Data("{\"v\":1,\"archived\":".utf8) + list + Data("}".utf8)
            return try place(body, mtimeMs: nil, at: target, staging: paths.stagingDir) {
                try afterStaging()
                return SessionScanner.readHint(folder.dir) == folder.hint ? nil : "changed-since-scan"
            }
        case .trash(_, let id):
            let target = folder.dir.appendingPathComponent("\(id).json")
            let dest = paths.trashDir.appendingPathComponent(stamp, isDirectory: true)
                .appendingPathComponent(action.folder, isDirectory: true).appendingPathComponent("\(id).json")
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let reason = try changedSinceScan(target, folder.records[id]) { return reason }
            try rename(target, dest)
            return nil
        case .create(_, let id, let from, let patch), .overwrite(_, let id, let from, let patch):
            guard let winner = byKey[from]?.records[id] else { throw Failure(message: "source record missing") }
            let target = folder.dir.appendingPathComponent("\(id).json")
            var exclusive = false
            if case .create = action {
                exclusive = true
            }
            let source: Data
            do {
                source = try winner.loadBytes()
            } catch is SessionRecord.ChangedSinceScan {
                return "source-changed-since-scan"
            }
            let bytes = try patch.apply(to: source)
            do {
                return try place(bytes, mtimeMs: winner.mtimeMs, at: target, staging: paths.stagingDir, exclusive: exclusive) {
                    try afterStaging()
                    return exclusive ? nil : try changedSinceScan(target, folder.records[id])
                }
            } catch let error as POSIXError where exclusive && error.code == .EEXIST {
                // Claude created the record between the scan and now; the kernel refused to replace it.
                return "appeared-since-scan"
            }
        }
    }

    /// A target that no longer matches what the scan saw was touched by the app in the meantime.
    private static func changedSinceScan(_ target: URL, _ scanned: SessionRecord?) throws -> String? {
        guard let st = try lstat(target), let scanned else { return "vanished-since-scan" }
        guard SessionScanCache.Signature(st) == scanned.signature else { return "changed-since-scan" }
        // A restored file can have the size and the date of the one before.
        return try Digest256.of(Data(contentsOf: target)) == scanned.digest256 ? nil : "changed-since-scan"
    }

    private static func lstat(_ url: URL) throws -> stat? {
        var st = stat()
        if Darwin.lstat(url.path, &st) == 0 { return st }
        if errno == ENOENT { return nil }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func rename(_ from: URL, _ to: URL) throws {
        if Darwin.rename(from.path, to.path) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// Content is prepared in our own staging folder and renamed into place, so Claude's folders only
    /// ever see a complete, ordinary file and never a temporary one.
    /// With `exclusive` the final rename fails with EEXIST instead of replacing something that is already there.
    /// Returns what `beforeReplace` gave as its reason to leave `target` alone, or nil once it is written.
    static func place(_ bytes: Data, mtimeMs: Double?, at target: URL, staging: URL,
                      exclusive: Bool = false, beforeReplace: () throws -> String? = { nil }) throws -> String? {
        try FileManager.default.createDirectory(
            at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // createDirectory leaves an existing folder alone, so tighten it explicitly.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: staging.path)
        let tmp = staging.appendingPathComponent("\(UUID().uuidString).tmp")
        do {
            guard FileManager.default.createFile(atPath: tmp.path, contents: bytes, attributes: [.posixPermissions: 0o600]) else {
                throw StagingFailed()
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
            if let mtimeMs {
                let seconds = (mtimeMs / 1000).rounded(.down)
                let stamp = timespec(tv_sec: Int(seconds), tv_nsec: Int(((mtimeMs - seconds * 1000) * 1_000_000).rounded()))
                var times = [stamp, stamp]
                if utimensat(AT_FDCWD, tmp.path, &times, 0) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            }
            if let reason = try beforeReplace() {
                try FileManager.default.removeItem(at: tmp)
                return reason
            }
            if exclusive {
                if renamex_np(tmp.path, target.path, UInt32(RENAME_EXCL)) != 0 {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            } else {
                try rename(tmp, target)
            }
            return nil
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
    }

    private static func describe(_ error: Error) -> String {
        if let failure = error as? Failure { return failure.message }
        if error is StagingFailed { return "could not stage file" }
        if let posix = error as? POSIXError {
            switch posix.code {
            case .EACCES: return "EACCES"
            case .EPERM: return "EPERM"
            case .EROFS: return "EROFS"
            case .ENOSPC: return "ENOSPC"
            case .EIO: return "EIO"
            case .ENOENT: return "ENOENT"
            case .EEXIST: return "EEXIST"
            default: return String(cString: strerror(posix.code.rawValue))
            }
        }
        return error.localizedDescription
    }
}

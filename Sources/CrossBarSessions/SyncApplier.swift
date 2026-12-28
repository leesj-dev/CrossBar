import Foundation

public struct SyncResults: Sendable {
    public var done: [SyncAction] = []
    public var skipped: [(action: SyncAction, reason: String)] = []
    public var errors: [(action: SyncAction, error: String)] = []

    public init() {}
}

public enum SyncApplier {
    private struct Failure: Error { var message: String }

    /// Applies the actions one by one; a failure or a skip on one never stops the rest.
    public static func apply(_ actions: [SyncAction], scan: SessionScan, paths: SessionSyncPaths, stamp: String,
                             acknowledged: Set<String> = []) -> SyncResults {
        let byKey = Dictionary(scan.folders.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        var results = SyncResults()
        for action in actions {
            do {
                if let reason = try applyOne(action, byKey: byKey, paths: paths, stamp: stamp,
                                             acknowledged: acknowledged) {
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

    /// Copies the whole sessions folder to `backups/<name>`, keeping file times; an existing backup is never overwritten.
    public static func takeBackup(_ paths: SessionSyncPaths, name: String) throws {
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

    private static func applyOne(_ action: SyncAction, byKey: [String: SessionFolder], paths: SessionSyncPaths,
                                 stamp: String, acknowledged: Set<String>) throws -> String? {
        guard let folder = byKey[action.folder] else { throw Failure(message: "unknown folder") }
        switch action {
        case .hint(_, let ids):
            let target = folder.dir.appendingPathComponent(SessionScanner.hintFile)
            guard try lstat(target) != nil else { return "vanished-since-scan" }
            let list = try JSONSerialization.data(withJSONObject: ids)
            let body = Data("{\"v\":1,\"archived\":".utf8) + list + Data("}".utf8)
            try place(body, mtimeMs: nil, at: target, paths: paths)
            return nil
        case .trash(_, let id):
            let target = folder.dir.appendingPathComponent("\(id).json")
            if let reason = try changedSinceScan(target, folder.records[id]) { return reason }
            let dest = paths.trashDir.appendingPathComponent(stamp, isDirectory: true)
                .appendingPathComponent(action.folder, isDirectory: true).appendingPathComponent("\(id).json")
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try rename(target, dest)
            return nil
        case .create(_, let id, let from, let archived), .overwrite(_, let id, let from, let archived):
            guard let winner = byKey[from]?.records[id] else { throw Failure(message: "source record missing") }
            let target = folder.dir.appendingPathComponent("\(id).json")
            var exclusive = false
            if case .create = action {
                exclusive = true
            } else if let reason = try changedSinceScan(target, folder.records[id]) {
                return reason
            }
            let source: Data
            do {
                source = try winner.loadBytes()
            } catch is SessionRecord.ChangedSinceScan {
                return "source-changed-since-scan"
            }
            var bytes = try archived.map { try RecordJSON.withArchived(source, $0) } ?? source
            if acknowledged.contains(id) { bytes = try RecordJSON.acknowledged(bytes) }
            do {
                try place(bytes, mtimeMs: winner.mtimeMs, at: target, paths: paths, exclusive: exclusive)
            } catch let error as POSIXError where exclusive && error.code == .EEXIST {
                // Claude created the record between the scan and now; the kernel refused to replace it.
                return "appeared-since-scan"
            }
            return nil
        }
    }

    /// A target that no longer matches what the scan saw was touched by the app in the meantime.
    private static func changedSinceScan(_ target: URL, _ scanned: SessionRecord?) throws -> String? {
        guard let st = try lstat(target), let scanned else { return "vanished-since-scan" }
        let ts = st.st_mtimespec
        let mtimeMs = Double(ts.tv_sec) * 1000 + Double(ts.tv_nsec) / 1_000_000
        return mtimeMs != scanned.mtimeMs || Int(st.st_size) != scanned.size ? "changed-since-scan" : nil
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
    private static func place(_ bytes: Data, mtimeMs: Double?, at target: URL, paths: SessionSyncPaths,
                              exclusive: Bool = false) throws {
        try FileManager.default.createDirectory(
            at: paths.stagingDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // createDirectory leaves an existing folder alone, so tighten it explicitly.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: paths.stagingDir.path)
        let tmp = paths.stagingDir.appendingPathComponent("\(UUID().uuidString).tmp")
        do {
            guard FileManager.default.createFile(atPath: tmp.path, contents: bytes, attributes: [.posixPermissions: 0o600]) else {
                throw Failure(message: "could not stage file")
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
            if let mtimeMs {
                let seconds = (mtimeMs / 1000).rounded(.down)
                let stamp = timespec(tv_sec: Int(seconds), tv_nsec: Int(((mtimeMs - seconds * 1000) * 1_000_000).rounded()))
                var times = [stamp, stamp]
                if utimensat(AT_FDCWD, tmp.path, &times, 0) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            }
            if exclusive {
                if renamex_np(tmp.path, target.path, UInt32(RENAME_EXCL)) != 0 {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            } else {
                try rename(tmp, target)
            }
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
    }

    private static func describe(_ error: Error) -> String {
        if let failure = error as? Failure { return failure.message }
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

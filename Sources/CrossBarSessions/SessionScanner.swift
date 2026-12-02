import CryptoKit
import Foundation

public struct SessionRecord: Equatable, Sendable {
    public var id: String
    public var file: URL
    /// SHA-256 of the file's bytes, so copies are compared without keeping every record in memory.
    public var digest: Data
    /// The bytes, only for a record built in memory; a scanned record reads its file when the bytes are needed.
    public var contents: Data?
    public var size: Int
    public var mtimeMs: Double
    public var lastActivityAt: Double
    public var isArchived: Bool

    public init(id: String, file: URL, bytes: Data, size: Int, mtimeMs: Double, lastActivityAt: Double, isArchived: Bool) {
        self.init(id: id, file: file, digest: Self.digest(of: bytes), contents: bytes, size: size,
                  mtimeMs: mtimeMs, lastActivityAt: lastActivityAt, isArchived: isArchived)
    }

    init(id: String, file: URL, digest: Data, contents: Data?, size: Int, mtimeMs: Double, lastActivityAt: Double,
         isArchived: Bool) {
        self.id = id; self.file = file; self.digest = digest; self.contents = contents; self.size = size
        self.mtimeMs = mtimeMs; self.lastActivityAt = lastActivityAt; self.isArchived = isArchived
    }

    public static func digest(of bytes: Data) -> Data { Data(SHA256.hash(data: bytes)) }

    public struct ChangedSinceScan: Error, CustomStringConvertible {
        public var description: String { "changed-since-scan" }
    }

    /// The bytes the scan saw. Throws `ChangedSinceScan` when the file no longer holds them.
    public func loadBytes() throws -> Data {
        if let contents { return contents }
        let bytes = try Data(contentsOf: file)
        guard Self.digest(of: bytes) == digest else { throw ChangedSinceScan() }
        return bytes
    }
}

/// What the last scan read from each record file, keyed by path, so a file whose metadata has not changed
/// is not read and parsed again. A rewrite changes the inode or the change time, so it is always read.
public struct SessionScanCache: Sendable {
    struct Signature: Equatable {
        var dev: Int32, ino: UInt64, size: Int64, nlink: UInt16, mode: UInt16
        var mtime: Int, mtimeNs: Int, ctime: Int, ctimeNs: Int

        init(_ st: stat) {
            dev = st.st_dev; ino = st.st_ino; size = st.st_size; nlink = st.st_nlink; mode = st.st_mode
            mtime = st.st_mtimespec.tv_sec; mtimeNs = st.st_mtimespec.tv_nsec
            ctime = st.st_ctimespec.tv_sec; ctimeNs = st.st_ctimespec.tv_nsec
        }
    }

    enum Kept { case record(SessionRecord), invalid(String) }

    var entries: [String: (signature: Signature, kept: Kept)] = [:]
    /// Files the scan that filled this cache had to read.
    var parsed = 0

    public init() {}

    public var count: Int { entries.count }
}

public struct ArchiveHint: Equatable, Sendable {
    public var exists: Bool
    public var known: Bool
    public var ids: [String]

    public init(exists: Bool, known: Bool, ids: [String]) {
        self.exists = exists; self.known = known; self.ids = ids
    }
}

public struct SessionFolder: Equatable, Sendable {
    public var key: String
    public var account: String
    public var org: String
    public var dir: URL
    public var records: [String: SessionRecord]
    public var invalid: [String: String]
    public var hint: ArchiveHint

    public init(key: String, account: String, org: String, dir: URL,
                records: [String: SessionRecord], invalid: [String: String], hint: ArchiveHint) {
        self.key = key; self.account = account; self.org = org; self.dir = dir
        self.records = records; self.invalid = invalid; self.hint = hint
    }
}

public struct SessionScan: Sendable {
    public var folders: [SessionFolder]
    public var fileCount: Int
    public var validCount: Int
    /// Record files read and parsed by this scan, as opposed to taken from the cache.
    public var parsedCount: Int

    public init(folders: [SessionFolder], fileCount: Int, validCount: Int, parsedCount: Int = 0) {
        self.folders = folders; self.fileCount = fileCount; self.validCount = validCount; self.parsedCount = parsedCount
    }
}

public enum SessionScanner {
    /// Claude Desktop skips record files above this size, so a larger one is not worth mirroring.
    public static let maxRecordBytes = 10 * 1024 * 1024
    public static let hintFile = "archived-sessions.idx"

    private static let uuid = "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
    private static let uuidName = try! NSRegularExpression(pattern: "^\(uuid)$", options: .caseInsensitive)
    static let recordName = try! NSRegularExpression(pattern: "^(local_\(uuid))\\.json$", options: .caseInsensitive)

    static func firstGroup(_ re: NSRegularExpression, _ s: String) -> String? {
        let range = NSRange(s.startIndex..., in: s)
        guard let m = re.firstMatch(in: s, range: range), let r = Range(m.range(at: 1), in: s) else { return nil }
        return String(s[r])
    }

    private static func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
        re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    private static func lstat(_ url: URL) -> (stat: stat?, errno: Int32) {
        var st = stat()
        return Darwin.lstat(url.path, &st) == 0 ? (st, 0) : (nil, errno)
    }

    private static func errnoName(_ code: Int32) -> String {
        switch code {
        case EACCES: "EACCES"
        case EPERM: "EPERM"
        case EIO: "EIO"
        case EISDIR: "EISDIR"
        case ELOOP: "ELOOP"
        case ENOENT: "ENOENT"
        default: "unknown"
        }
    }

    /// Entry names of a folder; nil when it vanished (or stopped being a folder) since it was listed.
    static func listNames(_ dir: URL) throws -> [String]? {
        do {
            return try FileManager.default.contentsOfDirectory(atPath: dir.path)
        } catch let error as NSError {
            let code = (error.userInfo[NSUnderlyingErrorKey] as? NSError).map { Int32($0.code) }
            if error.code == NSFileReadNoSuchFileError || code == ENOENT || code == ENOTDIR { return nil }
            throw error
        }
    }

    /// Real (non-symlink) directories whose names are UUIDs, sorted. A missing parent is empty.
    private static func realDirs(_ dir: URL) throws -> [String] {
        guard let names = try listNames(dir) else { return [] }
        return names.filter { name in
            guard matches(uuidName, name), let st = lstat(dir.appendingPathComponent(name)).stat else { return false }
            return st.st_mode & S_IFMT == S_IFDIR
        }.sorted()
    }

    private enum Outcome {
        case record(SessionRecord)
        case invalid(String)
        case gone
    }

    /// The `local_<uuid>` part of a record file name, as the `recordName` pattern would find it. A pass looks at
    /// every name in every folder, and this runs far faster than the regular expression.
    static func recordID(_ name: String) -> String? {
        let utf8 = name.utf8
        guard utf8.count == 47 else { return nil }
        let bytes = Array(utf8)
        func lower(_ b: UInt8) -> UInt8 { b >= 65 && b <= 90 ? b | 0x20 : b }
        guard Array("local_".utf8).enumerated().allSatisfy({ lower(bytes[$0.offset]) == $0.element }),
              Array(".json".utf8).enumerated().allSatisfy({ lower(bytes[42 + $0.offset]) == $0.element }) else { return nil }
        for i in 6..<42 {
            let b = lower(bytes[i])
            if [14, 19, 24, 29].contains(i) {
                guard b == UInt8(ascii: "-") else { return nil }
            } else {
                guard (b >= 48 && b <= 57) || (b >= 97 && b <= 102) else { return nil }
            }
        }
        return String(decoding: bytes[0..<42], as: UTF8.self)
    }

    private static func readRecord(dir: URL, dirPath: String, name: String, id: String, maxBytes: Int,
                                   old: SessionScanCache, new: inout SessionScanCache) -> Outcome {
        let path = dirPath + "/" + name
        var raw = stat()
        let found: stat? = Darwin.lstat(path, &raw) == 0 ? raw : nil
        let err = found == nil ? errno : 0
        guard let st = found else { return err == ENOENT ? .gone : .invalid("unreadable:\(errnoName(err))") }
        if st.st_mode & S_IFMT != S_IFREG { return .invalid("not-regular") }
        if st.st_nlink > 1 { return .invalid("hardlink") }
        if Int(st.st_size) > maxBytes { return .invalid("oversized") }
        let signature = SessionScanCache.Signature(st)
        if let entry = old.entries[path], entry.signature == signature {
            new.entries[path] = entry
            switch entry.kept {
            case .record(let r): return .record(r)
            case .invalid(let reason): return .invalid(reason)
            }
        }
        // JSONSerialization autoreleases what it builds, and a pass is one long call with no run loop turn
        // to drain it, so without a pool of its own a full scan holds every parsed record at once.
        new.parsed += 1
        let file = dir.appendingPathComponent(name)
        let outcome = autoreleasepool { parseRecord(file, id: id, st: st) }
        switch outcome {
        case .record(let r): new.entries[path] = (signature, .record(r))
        // An unreadable file may become readable without being rewritten, so only content verdicts are kept.
        case .invalid(let reason) where !reason.hasPrefix("unreadable"): new.entries[path] = (signature, .invalid(reason))
        case .invalid, .gone: break
        }
        return outcome
    }

    private static func parseRecord(_ file: URL, id: String, st: stat) -> Outcome {
        let bytes: Data
        do {
            bytes = try Data(contentsOf: file)
        } catch let error as NSError {
            let posix = (error.userInfo[NSUnderlyingErrorKey] as? NSError).map { Int32($0.code) }
            if error.code == NSFileReadNoSuchFileError || posix == ENOENT { return .gone }
            return .invalid("unreadable:\(errnoName(posix ?? 0))")
        } catch {
            return .invalid("unreadable:unknown")
        }
        guard let parsed = try? JSONSerialization.jsonObject(with: bytes, options: [.fragmentsAllowed]) else {
            return .invalid("bad-json")
        }
        guard let object = parsed as? [String: Any] else { return .invalid("not-object") }
        guard object["sessionId"] as? String == id else { return .invalid("id-mismatch") }
        let ts = st.st_mtimespec
        let activity = object["lastActivityAt"] as? NSNumber
        let archived = object["isArchived"] as? NSNumber
        return .record(SessionRecord(
            id: id, file: file, digest: SessionRecord.digest(of: bytes), contents: nil, size: bytes.count,
            mtimeMs: Double(ts.tv_sec) * 1000 + Double(ts.tv_nsec) / 1_000_000,
            lastActivityAt: activity.flatMap { isBool($0) ? nil : $0.doubleValue } ?? 0,
            isArchived: archived.map { isBool($0) && $0.boolValue } ?? false
        ))
    }

    private static func isBool(_ n: NSNumber) -> Bool { CFGetTypeID(n) == CFBooleanGetTypeID() }

    private static func readHint(_ dir: URL) -> ArchiveHint {
        let file = dir.appendingPathComponent(hintFile)
        guard let st = lstat(file).stat else { return ArchiveHint(exists: false, known: false, ids: []) }
        let unknown = ArchiveHint(exists: true, known: false, ids: [])
        guard st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
              let data = try? Data(contentsOf: file),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (object["v"] as? NSNumber).map({ !isBool($0) && $0.intValue == 1 && $0.doubleValue == 1 }) == true,
              let ids = object["archived"] as? [Any] else { return unknown }
        let strings = ids.compactMap { $0 as? String }
        guard strings.count == ids.count else { return unknown }
        return ArchiveHint(exists: true, known: true, ids: strings)
    }

    public static func scan(root: URL, maxBytes: Int = maxRecordBytes) throws -> SessionScan {
        var cache = SessionScanCache()
        return try scan(root: root, maxBytes: maxBytes, cache: &cache)
    }

    /// Reads only the record files that changed since the scan that filled `cache`, and refills it.
    public static func scan(root: URL, maxBytes: Int = maxRecordBytes, cache: inout SessionScanCache) throws -> SessionScan {
        var next = SessionScanCache()
        defer { cache = next }
        var folders: [SessionFolder] = []
        var fileCount = 0
        var validCount = 0
        for account in try realDirs(root) {
            let accountDir = root.appendingPathComponent(account, isDirectory: true)
            for org in try realDirs(accountDir) {
                let dir = accountDir.appendingPathComponent(org, isDirectory: true)
                var records: [String: SessionRecord] = [:]
                var invalid: [String: String] = [:]
                guard let names = try listNames(dir) else { continue } // the org folder vanished after the listing
                let dirPath = dir.path
                for name in names.sorted() {
                    guard let id = recordID(name) else { continue }
                    switch readRecord(dir: dir, dirPath: dirPath, name: name, id: id, maxBytes: maxBytes,
                                      old: cache, new: &next) {
                    case .gone: continue // the app can remove a record between the listing and the read
                    case .record(let r): fileCount += 1; validCount += 1; records[id] = r
                    case .invalid(let reason): fileCount += 1; invalid[id] = reason
                    }
                }
                folders.append(SessionFolder(key: "\(account)/\(org)", account: account, org: org, dir: dir,
                                             records: records, invalid: invalid, hint: readHint(dir)))
            }
        }
        return SessionScan(folders: folders, fileCount: fileCount, validCount: validCount, parsedCount: next.parsed)
    }
}

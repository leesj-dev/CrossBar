import CryptoKit
import Foundation

/// Inline 32-byte SHA-256 digest stored without heap allocation.
public struct Digest256: Equatable, Hashable, Sendable {
    public var a: UInt64
    public var b: UInt64
    public var c: UInt64
    public var d: UInt64

    public init(_ data: Data) {
        assert(data.count == 32)
        (a, b, c, d) = data.withUnsafeBytes { raw in
            (raw.loadUnaligned(fromByteOffset: 0, as: UInt64.self),
             raw.loadUnaligned(fromByteOffset: 8, as: UInt64.self),
             raw.loadUnaligned(fromByteOffset: 16, as: UInt64.self),
             raw.loadUnaligned(fromByteOffset: 24, as: UInt64.self))
        }
    }

    public static func of(_ bytes: Data) -> Digest256 {
        let hash = SHA256.hash(data: bytes)
        return hash.withUnsafeBytes { raw in
            Digest256(
                a: raw.loadUnaligned(fromByteOffset: 0, as: UInt64.self),
                b: raw.loadUnaligned(fromByteOffset: 8, as: UInt64.self),
                c: raw.loadUnaligned(fromByteOffset: 16, as: UInt64.self),
                d: raw.loadUnaligned(fromByteOffset: 24, as: UInt64.self)
            )
        }
    }

    private init(a: UInt64, b: UInt64, c: UInt64, d: UInt64) {
        self.a = a; self.b = b; self.c = c; self.d = d
    }

    public var data: Data {
        var copy = self
        return withUnsafeBytes(of: &copy) { Data($0) }
    }
}

public struct SessionRecord: Equatable, Sendable {
    public var id: String
    /// Stored as a path string rather than `URL` to avoid retaining `NSURL` + `_FileCache` per record.
    public var path: String
    public var file: URL {
        get { URL(fileURLWithPath: path) }
        set { path = newValue.path }
    }
    /// Inline SHA-256 of the file's bytes, so copies are compared without heap-allocating `Data` per record.
    public var digest256: Digest256
    public var digest: Data {
        get { digest256.data }
        set { digest256 = Digest256(newValue) }
    }
    /// The bytes, only for a record built in memory; a scanned record reads its file when the bytes are needed.
    public var contents: Data?
    public var size: Int
    public var mtimeMs: Double
    public var lastActivityAt: Double
    public var isArchived: Bool
    /// When the record says the session waits for the user: the time (ms) an acknowledgement has to reach
    /// to cover it. Nil when it asks for nothing.
    public var waitingSince: Double?

    public init(id: String, file: URL, bytes: Data, size: Int, mtimeMs: Double, lastActivityAt: Double, isArchived: Bool,
                waitingSince: Double? = nil) {
        self.init(id: id, path: file.path, digest256: .of(bytes), contents: bytes, size: size,
                  mtimeMs: mtimeMs, lastActivityAt: lastActivityAt, isArchived: isArchived, waitingSince: waitingSince)
    }

    init(id: String, path: String, digest256: Digest256, contents: Data?, size: Int, mtimeMs: Double,
         lastActivityAt: Double, isArchived: Bool, waitingSince: Double? = nil) {
        self.waitingSince = waitingSince
        self.id = id; self.path = path; self.digest256 = digest256; self.contents = contents; self.size = size
        self.mtimeMs = mtimeMs; self.lastActivityAt = lastActivityAt; self.isArchived = isArchived
    }

    public static func digest(of bytes: Data) -> Data { Data(SHA256.hash(data: bytes)) }

    public struct ChangedSinceScan: Error, CustomStringConvertible {
        public var description: String { "changed-since-scan" }
    }

    /// The bytes the scan saw. Throws `ChangedSinceScan` when the file no longer holds them.
    public func loadBytes() throws -> Data {
        if let contents { return contents }
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        guard Digest256.of(bytes) == digest256 else { throw ChangedSinceScan() }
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
    // The patterns are constants, so they can only fail while they are being written.
    // swiftlint:disable:next force_try
    private static let uuidName = try! NSRegularExpression(pattern: "^\(uuid)$", options: .caseInsensitive)
    // swiftlint:disable:next force_try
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
        let outcome = autoreleasepool { parseRecord(path: path, id: id, st: st) }
        switch outcome {
        case .record(let r): new.entries[path] = (signature, .record(r))
        // An unreadable file may become readable without being rewritten, so only content verdicts are kept.
        case .invalid(let reason) where !reason.hasPrefix("unreadable"): new.entries[path] = (signature, .invalid(reason))
        case .invalid, .gone: break
        }
        return outcome
    }

    private struct RawSessionRecord: Decodable {
        var sessionId: String?
        var lastActivityAt: Double?
        var lastTurnEdgeAt: Double?
        var workedElsewhereAt: Double?
        var isArchived: Bool?
        var hasError = false
        var errorAt: Double?
        var standingAskAt: Double?
        var statusCategory: String?

        private enum CodingKeys: String, CodingKey {
            case sessionId, lastActivityAt, lastTurnEdgeAt, workedElsewhereAt, isArchived, error, errorAt, standingAsk, postTurnSummary
        }
        private enum AskKeys: String, CodingKey { case at }
        private enum SummaryKeys: String, CodingKey { case category = "status_category" }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            sessionId = try? c.decode(String.self, forKey: .sessionId)
            lastActivityAt = try? c.decode(Double.self, forKey: .lastActivityAt)
            lastTurnEdgeAt = try? c.decode(Double.self, forKey: .lastTurnEdgeAt)
            workedElsewhereAt = try? c.decode(Double.self, forKey: .workedElsewhereAt)
            isArchived = try? c.decode(Bool.self, forKey: .isArchived)
            hasError = (try? c.decode(String.self, forKey: .error))?.isEmpty == false
            errorAt = try? c.decode(Double.self, forKey: .errorAt)
            let ask = try? c.nestedContainer(keyedBy: AskKeys.self, forKey: .standingAsk)
            standingAskAt = try? ask?.decode(Double.self, forKey: .at)
            let summary = try? c.nestedContainer(keyedBy: SummaryKeys.self, forKey: .postTurnSummary)
            statusCategory = try? summary?.decode(String.self, forKey: .category)
        }

        /// The same latest time the app records when the session is marked completed. The app dates a session
        /// by the end of its last turn; `lastActivityAt` is usually a few milliseconds later, so comparing a
        /// mark with it would reject the mark. Only records without a turn time are dated by it.
        var waitingSince: Double? {
            guard hasError || standingAskAt != nil || RecordJSON.waitingCategories.contains(statusCategory ?? "") else { return nil }
            let turn = lastTurnEdgeAt.map { max($0, workedElsewhereAt ?? 0) }
            return max(turn ?? lastActivityAt ?? 0, errorAt ?? 0, standingAskAt ?? 0)
        }
    }

    private static func parseRecord(path: String, id: String, st: stat) -> Outcome {
        let bytes: Data
        do {
            bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch let error as NSError {
            let posix = (error.userInfo[NSUnderlyingErrorKey] as? NSError).map { Int32($0.code) }
            if error.code == NSFileReadNoSuchFileError || posix == ENOENT { return .gone }
            return .invalid("unreadable:\(errnoName(posix ?? 0))")
        } catch {
            return .invalid("unreadable:unknown")
        }
        let raw: RawSessionRecord
        do {
            raw = try JSONDecoder().decode(RawSessionRecord.self, from: bytes)
        } catch DecodingError.typeMismatch(_, let context) where context.codingPath.isEmpty {
            return .invalid("not-object")
        } catch {
            return .invalid("bad-json")
        }
        guard raw.sessionId == id else { return .invalid("id-mismatch") }
        let ts = st.st_mtimespec
        return .record(SessionRecord(
            id: id, path: path, digest256: .of(bytes), contents: nil, size: bytes.count,
            mtimeMs: Double(ts.tv_sec) * 1000 + Double(ts.tv_nsec) / 1_000_000,
            lastActivityAt: raw.lastActivityAt ?? 0,
            isArchived: raw.isArchived ?? false,
            waitingSince: raw.waitingSince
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
    public static func scan(root: URL, keyPrefix: String = "", maxBytes: Int = maxRecordBytes,
                            cache: inout SessionScanCache) throws -> SessionScan {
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
                folders.append(SessionFolder(key: "\(keyPrefix)\(account)/\(org)", account: account, org: org, dir: dir,
                                             records: records, invalid: invalid, hint: readHint(dir)))
            }
        }
        return SessionScan(folders: folders, fileCount: fileCount, validCount: validCount, parsedCount: next.parsed)
    }
}

import CrossBarSystem
import Foundation

/// What each folder held, and which sessions it had archived, after the last pass.
struct ArchiveMemory: Codable, Equatable, Sendable {
    var consensus: [String]
    var folders: [String: [String]]

    init(consensus: [String] = [], folders: [String: [String]] = [:]) {
        self.consensus = consensus; self.folders = folders
    }

    private enum CodingKeys: String, CodingKey { case consensus, folders }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        consensus = try c.decodeIfPresent([String].self, forKey: .consensus) ?? []
        folders = try c.decodeIfPresent([String: [String]].self, forKey: .folders) ?? [:]
    }
}

/// The persisted memory of the session sync; the JSON keys match the original tool's `state.json`.
struct SyncState: Codable, Equatable, Sendable {
    var version: Int
    var known: [String: [String]]
    /// Session id to the time (ms) it was seen deleted.
    var tombstones: [String: Double]
    var held: [String: [String]]
    var firstBackup: String?
    var lastChange: Double?
    var archive: ArchiveMemory?
    /// Session id to the time (ms) up to which the user marked it completed. Kept here because Claude
    /// forgets its own copy when the account changes.
    var acknowledged: [String: Double]?
    /// By list path: the scheduled tasks and the task backlog, which are merged item by item.
    var lists: [String: ListMemory]?

    static let empty = SyncState()

    init(version: Int = 1, known: [String: [String]] = [:], tombstones: [String: Double] = [:],
         held: [String: [String]] = [:], firstBackup: String? = nil, lastChange: Double? = nil,
         archive: ArchiveMemory? = nil, acknowledged: [String: Double]? = nil,
         lists: [String: ListMemory]? = nil) {
        self.lists = lists
        self.acknowledged = acknowledged
        self.version = version; self.known = known; self.tombstones = tombstones; self.held = held
        self.firstBackup = firstBackup; self.lastChange = lastChange; self.archive = archive
    }

    private enum CodingKeys: String, CodingKey { case version, known, tombstones, held, firstBackup, lastChange, archive, acknowledged, lists }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        known = try c.decodeIfPresent([String: [String]].self, forKey: .known) ?? [:]
        tombstones = try c.decodeIfPresent([String: Double].self, forKey: .tombstones) ?? [:]
        held = try c.decodeIfPresent([String: [String]].self, forKey: .held) ?? [:]
        firstBackup = try c.decodeIfPresent(String.self, forKey: .firstBackup)
        lastChange = try c.decodeIfPresent(Double.self, forKey: .lastChange)
        archive = try c.decodeIfPresent(ArchiveMemory.self, forKey: .archive)
        acknowledged = try c.decodeIfPresent([String: Double].self, forKey: .acknowledged)
        lists = try c.decodeIfPresent([String: ListMemory].self, forKey: .lists)
    }
}

/// Where the session sync reads Claude Desktop's folders and keeps its own files.
public struct SessionSyncPaths: Sendable {
    public var sessionsRoot: URL
    public var mainLog: URL
    /// Claude's `config.json`, which names the signed-in account when the log can't.
    var appConfig: URL?
    /// Claude's web local storage, which holds the sessions marked as completed.
    public var localStorage: URL?
    var stateDir: URL
    /// Claude Desktop signed in with an API key (or another third-party provider) runs on a data folder of its
    /// own, `Claude-3p`, with its own sessions. Nil leaves it out.
    public var apiSessionsRoot: URL?

    /// Folder keys under `apiSessionsRoot` start with this, so they never meet a key of `sessionsRoot`.
    static let apiKeyPrefix = "Claude-3p/"

    /// With the API folder in the sync the state has a file of its own: a CrossBar that does not know that folder
    /// would read its remembered sessions as vanished and offer to delete them everywhere.
    var stateFile: URL {
        apiSessionsRoot == nil ? legacyStateFile : stateDir.appendingPathComponent("state-with-api.json")
    }
    var legacyStateFile: URL { stateDir.appendingPathComponent("state.json") }
    public var lockFile: URL { stateDir.appendingPathComponent("lock") }
    var stagingDir: URL { stateDir.appendingPathComponent("staging", isDirectory: true) }
    var backupsDir: URL { stateDir.appendingPathComponent("backups", isDirectory: true) }
    var trashDir: URL { stateDir.appendingPathComponent("trash", isDirectory: true) }

    public init(sessionsRoot: URL, mainLog: URL, stateDir: URL, appConfig: URL? = nil,
                localStorage: URL? = nil, apiSessionsRoot: URL? = nil) {
        self.localStorage = localStorage
        self.sessionsRoot = sessionsRoot; self.mainLog = mainLog; self.stateDir = stateDir
        self.appConfig = appConfig
        self.apiSessionsRoot = apiSessionsRoot
    }

    public static func standard(home: URL) -> SessionSyncPaths {
        let library = home.appendingPathComponent("Library", isDirectory: true)
        let support = library.appendingPathComponent("Application Support", isDirectory: true)
        return SessionSyncPaths(
            sessionsRoot: support.appendingPathComponent("Claude/claude-code-sessions", isDirectory: true),
            mainLog: library.appendingPathComponent("Logs/Claude/main.log"),
            stateDir: support.appendingPathComponent("CrossBar/session-sync", isDirectory: true),
            appConfig: support.appendingPathComponent("Claude/config.json"),
            localStorage: support.appendingPathComponent("Claude/Local Storage/leveldb", isDirectory: true),
            apiSessionsRoot: support.appendingPathComponent("Claude-3p/claude-code-sessions", isDirectory: true))
    }
}

extension SyncState {
    struct NewerState: LocalizedError {
        var errorDescription: String? { "a newer CrossBar saved the sync state" }
    }

    /// Saving a newer version's state as this one would lose what it added, and so would setting it aside
    /// as unreadable, so the pass stops instead.
    private static func refuseNewer(_ data: Data) throws {
        struct Header: Decodable { var version: Int? }
        if let version = (try? JSONDecoder().decode(Header.self, from: data))?.version, version > SyncState.empty.version {
            throw NewerState()
        }
    }

    /// A missing file is an empty state. A file that does not parse is set aside and replaced by an empty
    /// state: with nothing remembered, nothing counts as deleted, so starting over is safe.
    static func load(_ paths: SessionSyncPaths) throws -> SyncState {
        if paths.stateFile != paths.legacyStateFile,
           !FileManager.default.fileExists(atPath: paths.stateFile.path),
           let data = try? Data(contentsOf: paths.legacyStateFile) {
            try refuseNewer(data)
            if var state = try? JSONDecoder().decode(SyncState.self, from: data) {
                state.firstBackup = nil // that backup, if any, did not include the API folder
                return state
            }
        }
        let data: Data
        do {
            data = try Data(contentsOf: paths.stateFile)
        } catch let error as NSError {
            let posix = (error.userInfo[NSUnderlyingErrorKey] as? NSError).map { Int32($0.code) }
            if error.code == NSFileReadNoSuchFileError || posix == ENOENT { return .empty }
            throw error
        }
        try refuseNewer(data)
        if let state = try? JSONDecoder().decode(SyncState.self, from: data) { return state }
        let ms = Int((Date().timeIntervalSince1970 * 1000).rounded())
        let aside = paths.stateFile.deletingLastPathComponent().appendingPathComponent("state.json.corrupt-\(ms)")
        try FileManager.default.copyItem(at: paths.stateFile, to: aside)
        // Without a file here, the next pass would read the legacy one, whose old lists make sessions look deleted.
        try SyncState.empty.save(paths)
        return .empty
    }

    func save(_ paths: SessionSyncPaths) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try writePrivate(try encoder.encode(self), to: paths.stateFile)
    }
}

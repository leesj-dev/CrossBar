import CrossBarUsage
import Darwin
import Foundation
import SQLite3

public enum SessionTool: String, Sendable, CaseIterable {
    case claudeCode
    case codex
    case antigravity
    case copilot
    case opencode
    case grok

    public var label: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        case .copilot: "Copilot"
        case .opencode: "OpenCode"
        case .grok: "Grok"
        }
    }

    public var iconID: String {
        switch self {
        case .claudeCode: "claude"
        case .codex: "codex"
        case .antigravity: "antigravity"
        case .copilot: "copilot"
        case .opencode: "opencode"
        case .grok: "grok"
        }
    }
}

/// Another Mac that has a session.
public struct SessionDevice: Equatable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public struct SessionSummary: Identifiable, Equatable, Sendable {
    public let id: String
    public let tool: SessionTool
    public let sessionID: String
    public let title: String
    public let projectPath: String?
    public let lastActivity: Date
    public let isRunning: Bool
    /// Nil on this Mac.
    public let device: SessionDevice?

    public init(id: String, tool: SessionTool, sessionID: String, title: String, projectPath: String?,
                lastActivity: Date, isRunning: Bool, device: SessionDevice? = nil) {
        self.id = id
        self.tool = tool
        self.sessionID = sessionID
        self.title = title
        self.projectPath = projectPath
        self.lastActivity = lastActivity
        self.isRunning = isRunning
        self.device = device
    }

    public var resumeCommand: String {
        let command = switch tool {
        case .claudeCode: "claude --resume \(sessionID)"
        case .codex: "codex resume \(sessionID)"
        case .antigravity: "open -a Antigravity"
        case .copilot: "code ."
        case .opencode: "opencode --session \(sessionID)"
        case .grok: "grok --resume \(sessionID)"
        }
        guard let projectPath else { return command }
        let escaped = projectPath.replacingOccurrences(of: "'", with: "'\\''")
        switch tool {
        case .antigravity:
            return "open -a Antigravity '\(escaped)'"
        case .copilot:
            return "code '\(escaped)'"
        case .claudeCode, .codex, .opencode, .grok:
            return "cd '\(escaped)' && \(command)"
        }
    }
}

public struct SessionPageCursor: Codable, Equatable, Sendable {
    public var lastActivity: Date
    public var id: String

    public init(lastActivity: Date, id: String) {
        self.lastActivity = lastActivity
        self.id = id
    }
}

public struct SessionPage: Equatable, Sendable {
    public let sessions: [SessionSummary]
    public let hasMore: Bool
    public let nextCursor: SessionPageCursor?

    public init(sessions: [SessionSummary], hasMore: Bool, nextCursor: SessionPageCursor? = nil) {
        self.sessions = sessions
        self.hasMore = hasMore
        self.nextCursor = nextCursor
    }
}

public struct SessionCatalogSources: Sendable {
    public var desktopSessionsRoot: URL
    /// The sessions of Claude Desktop signed in with an API key.
    public var apiDesktopSessionsRoot: URL?
    public var claudeConfigDir: URL
    public var codexHome: URL
    public var geminiHome: URL?
    public var copilotWorkspaceStorage: URL?
    public var opencodeDataDir: URL?
    public var grokSessionsRoot: URL?

    public init(
        desktopSessionsRoot: URL,
        claudeConfigDir: URL,
        codexHome: URL,
        geminiHome: URL? = nil,
        copilotWorkspaceStorage: URL? = nil,
        opencodeDataDir: URL? = nil,
        grokSessionsRoot: URL? = nil,
        apiDesktopSessionsRoot: URL? = nil
    ) {
        self.desktopSessionsRoot = desktopSessionsRoot
        self.claudeConfigDir = claudeConfigDir
        self.codexHome = codexHome
        self.geminiHome = geminiHome
        self.copilotWorkspaceStorage = copilotWorkspaceStorage
        self.opencodeDataDir = opencodeDataDir
        self.grokSessionsRoot = grokSessionsRoot
        self.apiDesktopSessionsRoot = apiDesktopSessionsRoot
    }

    public static func standard(environment: [String: String], home: URL) -> Self {
        func dir(_ key: String, _ fallback: String) -> URL {
            if let value = environment[key], !value.isEmpty { return URL(fileURLWithPath: value, isDirectory: true) }
            return home.appendingPathComponent(fallback, isDirectory: true)
        }
        let opencode: URL = if let custom = environment["OPENCODE_DATA_DIR"], !custom.isEmpty {
            URL(fileURLWithPath: custom, isDirectory: true)
        } else if let xdg = environment["XDG_DATA_HOME"], !xdg.isEmpty {
            URL(fileURLWithPath: xdg, isDirectory: true).appendingPathComponent("opencode", isDirectory: true)
        } else {
            home.appendingPathComponent(".local/share/opencode", isDirectory: true)
        }
        return Self(
            desktopSessionsRoot: home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions", isDirectory: true),
            claudeConfigDir: dir("CLAUDE_CONFIG_DIR", ".claude"),
            codexHome: dir("CODEX_HOME", ".codex"),
            geminiHome: home.appendingPathComponent(".gemini", isDirectory: true),
            copilotWorkspaceStorage: home.appendingPathComponent("Library/Application Support/Code/User/workspaceStorage", isDirectory: true),
            opencodeDataDir: opencode,
            grokSessionsRoot: dir("GROK_HOME", ".grok").appendingPathComponent("sessions", isDirectory: true),
            apiDesktopSessionsRoot: home.appendingPathComponent("Library/Application Support/Claude-3p/claude-code-sessions", isDirectory: true))
    }
}

/// Lists this Mac's recent Claude Code and Codex sessions. `limit` applies to each source (Desktop records, Claude
/// transcripts, Codex rollouts): only the newest files by modification time are parsed, so opening the tab costs about
/// the same however long the history is. The directory walk still stats every file.
public struct SessionCatalog: Sendable {
    private let sources: SessionCatalogSources
    private let limit: Int
    private let isProcessAlive: @Sendable (Int32) -> Bool
    private let openPaths: @Sendable () -> Set<String>
    private let now: @Sendable () -> Date
    /// Shared by every copy of this catalog, so a reread parses only the Desktop records that changed.
    private let desktopCache = FileCache<ParsedDesktopRecord>()
    /// The same for the other tools' files.
    private let transcriptCache = FileCache<(title: String, cwd: String?)>()
    private let codexCache = FileCache<(id: String, cwd: String?)>()
    private let copilotCache = FileCache<(sessionID: String?, title: String?)>()

    public init(sources: SessionCatalogSources, limit: Int = 50,
                isProcessAlive: @escaping @Sendable (Int32) -> Bool = OpenFileProbe.isAlive,
                openPaths: @escaping @Sendable () -> Set<String> = OpenFileProbe.codexOpenPaths,
                now: @escaping @Sendable () -> Date = Date.init) {
        self.sources = sources
        self.limit = limit
        self.isProcessAlive = isProcessAlive
        self.openPaths = openPaths
        self.now = now
    }

    public func load() -> [SessionSummary] {
        let runningClaude = runningClaudeSessionIDs()
        var rows: [String: SessionSummary] = [:] // keyed by session ID

        var desktopTitleMissing = Set<String>()
        var seenPaths: [String: String] = [:]
        let desktop = desktopRecords(maxFiles: limit)
        for record in desktop.records { // sorted newest first, ties by path, so the first copy of an ID wins
            guard seenPaths[record.sessionID] == nil else { continue }
            seenPaths[record.sessionID] = record.path
            if record.title == nil { desktopTitleMissing.insert(record.sessionID) }
            rows[record.sessionID] = SessionSummary(
                id: "\(SessionTool.claudeCode.rawValue):\(record.sessionID)", tool: .claudeCode, sessionID: record.sessionID,
                title: record.title ?? Self.untitled, projectPath: record.cwd, lastActivity: record.lastActivity,
                isRunning: runningClaude.contains(record.sessionID))
        }
        for transcript in claudeTranscripts(archivedIDs: desktop.archivedIDs) {
            let running = runningClaude.contains(transcript.sessionID)
            if let desktop = rows[transcript.sessionID] {
                rows[transcript.sessionID] = SessionSummary(
                    id: desktop.id, tool: .claudeCode, sessionID: desktop.sessionID,
                    title: desktopTitleMissing.contains(transcript.sessionID) ? transcript.title : desktop.title,
                    projectPath: desktop.projectPath ?? transcript.cwd,
                    lastActivity: max(desktop.lastActivity, transcript.modified), isRunning: desktop.isRunning || running)
            } else {
                rows[transcript.sessionID] = SessionSummary(
                    id: "\(SessionTool.claudeCode.rawValue):\(transcript.sessionID)", tool: .claudeCode,
                    sessionID: transcript.sessionID, title: transcript.title, projectPath: transcript.cwd,
                    lastActivity: transcript.modified, isRunning: running)
            }
        }
        var result = Array(rows.values)
        result.append(contentsOf: codexSessions(after: nil, fetchCount: limit, capBeforeParse: true))
        result.append(contentsOf: antigravitySessions(after: nil, fetchCount: limit))
        result.append(contentsOf: copilotSessions(after: nil, fetchCount: limit))
        result.append(contentsOf: opencodeSessions(after: nil, fetchCount: limit))
        result.append(contentsOf: grokSessions(after: nil, fetchCount: limit))
        return result.sorted {
            $0.lastActivity != $1.lastActivity ? $0.lastActivity > $1.lastActivity : $0.id < $1.id
        }
    }

    /// Loads one page of sessions strictly older than `cursor`, parsing at most `pageSize + 1` files per source.
    /// Pass `cursor == nil` for the first (newest) page and feed back `page.nextCursor` for subsequent pages.
    public func loadPage(after cursor: SessionPageCursor? = nil, pageSize: Int? = nil) -> SessionPage {
        let take = max(pageSize ?? limit, 0)
        guard take > 0 else { return SessionPage(sessions: [], hasMore: false, nextCursor: nil) }
        let fetchCount = take + 1

        var result = claudeCodeSessions(after: cursor, fetchCount: fetchCount)
        result.append(contentsOf: codexSessions(after: cursor, fetchCount: fetchCount, capBeforeParse: false))
        result.append(contentsOf: antigravitySessions(after: cursor, fetchCount: fetchCount))
        result.append(contentsOf: copilotSessions(after: cursor, fetchCount: fetchCount))
        result.append(contentsOf: opencodeSessions(after: cursor, fetchCount: fetchCount))
        result.append(contentsOf: grokSessions(after: cursor, fetchCount: fetchCount))
        result.sort {
            $0.lastActivity != $1.lastActivity ? $0.lastActivity > $1.lastActivity : $0.id < $1.id
        }
        let hasMore = result.count > take
        let page = Array(result.prefix(take))
        let nextCursor = hasMore ? page.last.map { SessionPageCursor(lastActivity: $0.lastActivity, id: $0.id) } : nil
        return SessionPage(sessions: page, hasMore: hasMore, nextCursor: nextCursor)
    }

    private static func isStrictlyAfter(_ date: Date, id: String, cursor: SessionPageCursor?) -> Bool {
        guard let cursor else { return true }
        if date != cursor.lastActivity { return date < cursor.lastActivity }
        return id > cursor.id
    }

    // MARK: Claude Desktop records

    fileprivate struct DesktopRecord {
        var sessionID: String
        var title: String?
        var cwd: String?
        var lastActivity: Date
        var path: String
    }

    fileprivate struct ParsedDesktopRecord {
        var rawSessionID: String
        var at: Double
        var record: DesktopRecord
        var archived: Bool
    }

    private struct RawDesktopRecord: Decodable {
        var sessionId: String
        var cliSessionId: String?
        var title: String?
        var cwd: String?
        var lastActivityAt: Double?
        var isArchived: Bool?

        private enum CodingKeys: String, CodingKey {
            case sessionId, cliSessionId, title, cwd, lastActivityAt, isArchived
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            sessionId = try c.decode(String.self, forKey: .sessionId)
            cliSessionId = try? c.decode(String.self, forKey: .cliSessionId)
            title = try? c.decode(String.self, forKey: .title)
            cwd = try? c.decode(String.self, forKey: .cwd)
            lastActivityAt = try? c.decode(Double.self, forKey: .lastActivityAt)
            isArchived = try? c.decode(Bool.self, forKey: .isArchived)
        }
    }

    /// The Desktop record in one `local_*.json` file. These files hold whole conversations (a few hundred
    /// kilobytes each, thousands of them), so we decode only the few metadata fields with `JSONDecoder`
    /// (avoiding building an ObjC dictionary/array tree for the conversation body) and `desktopCache` keeps
    /// what each one yields.
    private static func parseDesktopRecord(at url: URL) -> ParsedDesktopRecord? {
        autoreleasepool {
            guard let data = try? Data(contentsOf: url),
                  let raw = try? JSONDecoder().decode(RawDesktopRecord.self, from: data) else { return nil }
            let at = raw.lastActivityAt ?? 0
            return ParsedDesktopRecord(
                rawSessionID: raw.sessionId, at: at,
                record: DesktopRecord(
                    sessionID: nonEmpty(raw.cliSessionId) ?? raw.sessionId,
                    title: nonEmpty(raw.title),
                    cwd: nonEmpty(raw.cwd),
                    lastActivity: Date(timeIntervalSince1970: at / 1000), path: url.path),
                archived: raw.isArchived == true)
        }
    }

    /// What each file yielded, by path, valid while the file's modification date is unchanged.
    fileprivate final class FileCache<Parsed>: @unchecked Sendable {
        private struct Entry {
            var modified: Date
            var parsed: Parsed?
        }

        private let lock = NSLock()
        private var entries: [String: Entry] = [:]

        func parsed(_ path: String, modified: Date, parse: () -> Parsed?) -> (record: Parsed?, didParse: Bool) {
            if let entry = lock.withLock({ entries[path] }), entry.modified == modified { return (entry.parsed, false) }
            // Files are read by the thousand, and one can be hundreds of megabytes long.
            let parsed = autoreleasepool(invoking: parse)
            lock.withLock { entries[path] = Entry(modified: modified, parsed: parsed) }
            return (parsed, true)
        }

        func keep(_ paths: Set<String>) {
            lock.withLock { entries = entries.filter { paths.contains($0.key) } }
        }
    }

    /// Records of the newest `maxFiles` files (or all when `nil`), one per session, newest first (ties by path).
    /// Archived ones are dropped and their IDs returned so matching CLI transcripts are hidden too.
    private func desktopRecords(maxFiles: Int?) -> (records: [DesktopRecord], archivedIDs: Set<String>) {
        let fm = FileManager.default
        var files: [(url: URL, modified: Date)] = []
        let roots = [sources.desktopSessionsRoot, sources.apiDesktopSessionsRoot].compactMap { $0 }
        for account in roots.flatMap({ subdirectories(of: $0, fm) }) {
            for org in subdirectories(of: account, fm) {
                let items = (try? fm.contentsOfDirectory(at: org, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
                for file in items where file.lastPathComponent.hasPrefix("local_") && file.pathExtension == "json" {
                    files.append((file, modificationDate(file)))
                }
            }
        }
        let picked = maxFiles.map { newest(files, count: $0) } ?? files
        var newestByID: [String: (record: DesktopRecord, at: Double, archived: Bool)] = [:] // by the record's own sessionId
        var parsedCount = 0
        for file in picked {
            let outcome = desktopCache.parsed(file.url.path, modified: file.modified, parse: {
                Self.parseDesktopRecord(at: file.url)
            })
            if outcome.didParse { parsedCount += 1 }
            guard let parsed = outcome.record else { continue }
            let sessionId = parsed.rawSessionID
            if let existing = newestByID[sessionId],
               existing.at > parsed.at || (existing.at == parsed.at && existing.record.path < parsed.record.path) { continue }
            newestByID[sessionId] = (parsed.record, parsed.at, parsed.archived)
        }
        // Only the full walk sees every file, so only it may forget the ones that are gone.
        if maxFiles == nil { desktopCache.keep(Set(files.map(\.url.path))) }
        if parsedCount >= 50 { malloc_zone_pressure_relief(nil, 0) }
        var archivedIDs = Set<String>()
        for (rawID, entry) in newestByID where entry.archived {
            archivedIDs.insert(rawID)
            archivedIDs.insert(entry.record.sessionID)
        }
        // The newest copy decides, so an archived newest copy hides the session.
        let records = newestByID.values.filter { !$0.archived }.map(\.record).sorted {
            $0.lastActivity != $1.lastActivity ? $0.lastActivity > $1.lastActivity : $0.path < $1.path
        }
        return (records, archivedIDs)
    }

    private func claudeCodeSessions(after cursor: SessionPageCursor?, fetchCount: Int) -> [SessionSummary] {
        guard fetchCount > 0 else { return [] }
        let runningClaude = runningClaudeSessionIDs()
        let desktop = desktopRecords(maxFiles: nil)

        var desktopByID: [String: DesktopRecord] = [:]
        for record in desktop.records where desktopByID[record.sessionID] == nil {
            desktopByID[record.sessionID] = record
        }

        let fm = FileManager.default
        let projects = sources.claudeConfigDir.appendingPathComponent("projects", isDirectory: true)
        var transcriptFiles: [(url: URL, id: String, modified: Date, effectiveDate: Date)] = []
        var allTranscriptMaxDate: [String: Date] = [:]
        for project in subdirectories(of: projects, fm) {
            for file in (try? fm.contentsOfDirectory(at: project, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
                where file.pathExtension == "jsonl" {
                let id = file.deletingPathExtension().lastPathComponent
                if desktop.archivedIDs.contains(id) { continue }
                let modified = modificationDate(file)
                if let prev = allTranscriptMaxDate[id] {
                    if modified > prev { allTranscriptMaxDate[id] = modified }
                } else {
                    allTranscriptMaxDate[id] = modified
                }
                let effective = max(desktopByID[id]?.lastActivity ?? .distantPast, modified)
                transcriptFiles.append((file, id, modified, effective))
            }
        }

        transcriptCache.keep(Set(transcriptFiles.map(\.url.path)))

        // Deduplicate transcripts by session ID keeping the newest copy before cursor filtering,
        // so an older duplicate in another project folder cannot resurface on a later page.
        transcriptFiles.sort {
            if $0.effectiveDate != $1.effectiveDate { return $0.effectiveDate > $1.effectiveDate }
            if $0.modified != $1.modified { return $0.modified > $1.modified }
            return $0.url.path < $1.url.path
        }
        var seenBest = Set<String>()
        var uniqueCandidates: [(url: URL, id: String, modified: Date, effectiveDate: Date)] = []
        uniqueCandidates.reserveCapacity(transcriptFiles.count)
        for entry in transcriptFiles where seenBest.insert(entry.id).inserted {
            let summaryID = "\(SessionTool.claudeCode.rawValue):\(entry.id)"
            if Self.isStrictlyAfter(entry.effectiveDate, id: summaryID, cursor: cursor) {
                uniqueCandidates.append(entry)
            }
        }

        var rows: [SessionSummary] = []
        var parsedIDs = Set<String>()
        for entry in uniqueCandidates {
            if rows.count >= fetchCount { break }
            guard let parsed = transcript(entry.url, modified: entry.modified) else { continue }
            parsedIDs.insert(entry.id)
            let running = runningClaude.contains(entry.id)
            if let d = desktopByID[entry.id] {
                rows.append(SessionSummary(
                    id: "\(SessionTool.claudeCode.rawValue):\(d.sessionID)", tool: .claudeCode, sessionID: d.sessionID,
                    title: d.title ?? parsed.title,
                    projectPath: d.cwd ?? parsed.cwd,
                    lastActivity: max(d.lastActivity, entry.modified), isRunning: running))
            } else {
                rows.append(SessionSummary(
                    id: "\(SessionTool.claudeCode.rawValue):\(entry.id)", tool: .claudeCode,
                    sessionID: entry.id, title: parsed.title, projectPath: parsed.cwd,
                    lastActivity: entry.modified, isRunning: running))
            }
        }

        // Add Desktop-only sessions (no transcript file) that fall strictly after `cursor`.
        for (id, d) in desktopByID where !parsedIDs.contains(id) && allTranscriptMaxDate[id] == nil {
            let summaryID = "\(SessionTool.claudeCode.rawValue):\(d.sessionID)"
            guard Self.isStrictlyAfter(d.lastActivity, id: summaryID, cursor: cursor) else { continue }
            rows.append(SessionSummary(
                id: summaryID, tool: .claudeCode, sessionID: d.sessionID,
                title: d.title ?? Self.untitled, projectPath: d.cwd,
                lastActivity: d.lastActivity, isRunning: runningClaude.contains(d.sessionID)))
        }

        rows.sort {
            $0.lastActivity != $1.lastActivity ? $0.lastActivity > $1.lastActivity : $0.id < $1.id
        }
        return Array(rows.prefix(fetchCount))
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private func subdirectories(of url: URL, _ fm: FileManager) -> [URL] {
        let items = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        return items.map { $0.resolvingSymlinksInPath() }.filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
    }

    // MARK: Claude Code transcripts

    private struct Transcript {
        var sessionID: String
        var title: String
        var cwd: String?
        var modified: Date
    }

    private func claudeTranscripts(archivedIDs: Set<String>) -> [Transcript] {
        let fm = FileManager.default
        let projects = sources.claudeConfigDir.appendingPathComponent("projects", isDirectory: true)
        var files: [(url: URL, modified: Date)] = []
        for project in subdirectories(of: projects, fm) {
            for file in (try? fm.contentsOfDirectory(at: project, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
                where file.pathExtension == "jsonl" {
                let id = file.deletingPathExtension().lastPathComponent
                if archivedIDs.contains(id) { continue }
                files.append((file, modificationDate(file)))
            }
        }
        // `newest` is ordered newest first, so the first copy of an ID (same ID in two project folders) wins.
        var seen = Set<String>()
        return newest(files, count: limit).compactMap { entry in
            let id = entry.url.deletingPathExtension().lastPathComponent
            guard !seen.contains(id), let parsed = parseTranscript(entry.url) else { return nil }
            seen.insert(id)
            return Transcript(sessionID: id, title: parsed.title, cwd: parsed.cwd, modified: entry.modified)
        }
    }

    private func transcript(_ url: URL, modified: Date) -> (title: String, cwd: String?)? {
        transcriptCache.parsed(url.path, modified: modified) { parseTranscript(url) }.record
    }

    private func parseTranscript(_ url: URL) -> (title: String, cwd: String?)? {
        var customTitle: String?
        var summary: String?
        var firstUser: String?
        var cwd: String?
        do {
            try LineReader.forEachLine(in: url) { line in
                // Cheap pre-filter: only lines that can carry something we want get parsed.
                let wanted = Self.contains(line, "custom-title") || Self.contains(line, "summary")
                    || ((cwd == nil || firstUser == nil) && (Self.contains(line, "cwd") || Self.contains(line, "\"user\"")))
                guard wanted, let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
                if cwd == nil { cwd = Self.nonEmpty(object["cwd"] as? String) }
                switch object["type"] as? String {
                case "custom-title":
                    if let value = Self.nonEmpty(object["customTitle"] as? String) { customTitle = value }
                case "summary":
                    if let value = Self.nonEmpty(object["summary"] as? String) { summary = value }
                case "user":
                    if firstUser == nil, let message = object["message"] as? [String: Any],
                       let content = message["content"] as? String {
                        let first = content.trimmingCharacters(in: .whitespacesAndNewlines)
                            .split(separator: "\n", omittingEmptySubsequences: true).first
                            .map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
                        if !first.isEmpty { firstUser = String(first.prefix(80)) }
                    }
                default: break
                }
            }
        } catch {
            return nil
        }
        return (customTitle ?? summary ?? firstUser ?? Self.untitled, cwd)
    }

    private func runningClaudeSessionIDs() -> Set<String> {
        let dir = sources.claudeConfigDir.appendingPathComponent("sessions", isDirectory: true)
        var running = Set<String>()
        for file in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let pid = (object["pid"] as? NSNumber)?.int32Value,
                  let sessionId = object["sessionId"] as? String, isProcessAlive(pid) else { continue }
            running.insert(sessionId)
        }
        return running
    }

    // MARK: Codex rollouts

    private struct StopReading: Error {}

    private func codexSessions(after cursor: SessionPageCursor?, fetchCount: Int, capBeforeParse: Bool) -> [SessionSummary] {
        guard fetchCount > 0 else { return [] }
        let fm = FileManager.default
        let sessionsDir = sources.codexHome.appendingPathComponent("sessions", isDirectory: true).resolvingSymlinksInPath()
        var files: [(url: URL, modified: Date)] = []
        if let walker = fm.enumerator(at: sessionsDir, includingPropertiesForKeys: [.contentModificationDateKey]) {
            for case let url as URL in walker {
                let name = url.lastPathComponent
                guard name.hasPrefix("rollout-"), name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst") else { continue }
                let modified = modificationDate(url)
                if let cursor, modified > cursor.lastActivity { continue }
                files.append((url, modified))
            }
        }
        files.sort {
            $0.modified != $1.modified ? $0.modified > $1.modified : $0.url.path < $1.url.path
        }
        let candidates = capBeforeParse ? Array(files.prefix(fetchCount)) : files
        if cursor == nil { codexCache.keep(Set(files.map(\.url.path))) }
        guard !candidates.isEmpty else { return [] }
        let names = codexThreadNames()
        let open = Set(openPaths().map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path })
        var seen = Set<String>()
        var results: [SessionSummary] = []
        for entry in candidates {
            if results.count >= fetchCount { break }
            guard let meta = codexCache.parsed(entry.url.path, modified: entry.modified, parse: { firstLineMeta(entry.url) }).record,
                  seen.insert(meta.id).inserted else { continue }
            let summaryID = "\(SessionTool.codex.rawValue):\(meta.id)"
            guard Self.isStrictlyAfter(entry.modified, id: summaryID, cursor: cursor) else { continue }
            results.append(SessionSummary(
                id: summaryID, tool: .codex, sessionID: meta.id,
                title: names[meta.id] ?? Self.untitled, projectPath: meta.cwd, lastActivity: entry.modified,
                isRunning: open.contains(entry.url.resolvingSymlinksInPath().path)))
        }
        return results
    }

    /// Reads only the first line of a rollout.
    private func firstLineMeta(_ url: URL) -> (id: String, cwd: String?)? {
        var meta: (id: String, cwd: String?)?
        do {
            try LineReader.forEachLine(in: url) { line in
                if let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                   object["type"] as? String == "session_meta",
                   let payload = object["payload"] as? [String: Any], let id = payload["id"] as? String, !id.isEmpty {
                    meta = (id, payload["cwd"] as? String)
                }
                throw StopReading()
            }
        } catch is StopReading {
        } catch {
            return nil
        }
        return meta
    }

    /// The last `thread_name` per id in `session_index.jsonl`.
    private func codexThreadNames() -> [String: String] {
        var names: [String: String] = [:]
        let index = sources.codexHome.appendingPathComponent("session_index.jsonl")
        try? LineReader.forEachLine(in: index) { line in
            guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let id = object["id"] as? String, let name = object["thread_name"] as? String else { return }
            names[id] = name
        }
        return names
    }

    // MARK: Antigravity conversations

    private func antigravitySessions(after cursor: SessionPageCursor?, fetchCount: Int) -> [SessionSummary] {
        guard let geminiHome = sources.geminiHome, fetchCount > 0 else { return [] }
        let fm = FileManager.default
        var dbURLs: [URL] = []
        if let entries = try? fm.contentsOfDirectory(at: geminiHome, includingPropertiesForKeys: nil) {
            for entry in entries where entry.lastPathComponent.hasPrefix("antigravity") {
                let db = entry.appendingPathComponent("conversation_summaries.db")
                if fm.fileExists(atPath: db.path) { dbURLs.append(db) }
            }
        }
        if dbURLs.isEmpty {
            let fallback = geminiHome.appendingPathComponent("antigravity/conversation_summaries.db")
            if fm.fileExists(atPath: fallback.path) { dbURLs.append(fallback) }
        }
        let direct = geminiHome.appendingPathComponent("conversation_summaries.db")
        if dbURLs.isEmpty, fm.fileExists(atPath: direct.path) { dbURLs.append(direct) }

        var byID: [String: SessionSummary] = [:]
        for dbURL in dbURLs {
            let loaded: [SessionSummary] = (try? SQLiteSnapshotReader.withDatabase(at: dbURL) { db in
                let tables = SQLiteSnapshotReader.tableNames(in: db)
                guard tables.contains("conversation_summaries") else { return [] }
                let cols = SQLiteSnapshotReader.columnNames(in: db, table: "conversation_summaries")
                guard cols.contains("conversation_id"), cols.contains("last_modified_time") else { return [] }

                let titleExpr = cols.contains("title") ? "title" : "''"
                let previewExpr = cols.contains("preview") ? "preview" : "''"
                let wsExpr = cols.contains("workspace_uris") ? "workspace_uris" : "''"
                let statusExpr = cols.contains("status") ? "status" : "''"
                let idleExpr = cols.contains("not_fully_idle") ? "not_fully_idle" : "0"
                var filters: [String] = []
                if cols.contains("nesting_depth") { filters.append("nesting_depth = 0") }
                if cols.contains("parent_conversation_id") { filters.append("parent_conversation_id = ''") }
                if cols.contains("agent_name") { filters.append("(agent_name IS NULL OR agent_name = '')") }
                let whereClause = filters.isEmpty ? "" : "WHERE " + filters.joined(separator: " AND ")
                let sql = """
                SELECT conversation_id, \(titleExpr), \(previewExpr), last_modified_time, \(wsExpr), \(statusExpr), \(idleExpr)
                FROM conversation_summaries
                \(whereClause)
                ORDER BY last_modified_time DESC
                """

                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
                defer { sqlite3_finalize(stmt) }

                var rows: [SessionSummary] = []
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if rows.count >= fetchCount { break }
                    guard let idCStr = sqlite3_column_text(stmt, 0) else { continue }
                    let convID = String(cString: idCStr)
                    guard !convID.isEmpty else { continue }
                    let rawTime = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
                    let modified = rawTime.flatMap(Timestamp.parse) ?? .distantPast
                    let summaryID = "\(SessionTool.antigravity.rawValue):\(convID)"
                    guard Self.isStrictlyAfter(modified, id: summaryID, cursor: cursor) else { continue }

                    let rawTitle = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
                    let rawPreview = sqlite3_column_text(stmt, 2).map { String(cString: $0) }
                    let rawWorkspaces = sqlite3_column_text(stmt, 4).map { String(cString: $0) }
                    let status = sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? ""
                    let notFullyIdle = sqlite3_column_int(stmt, 6) != 0

                    let title = Self.nonEmpty(rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines))
                        ?? Self.firstLine(of: rawPreview)
                        ?? Self.untitled
                    let projectPath = Self.firstFilePath(fromJSONURIs: rawWorkspaces)
                    let isRunning = status == "CASCADE_RUN_STATUS_RUNNING" || notFullyIdle

                    rows.append(SessionSummary(
                        id: summaryID,
                        tool: .antigravity,
                        sessionID: convID,
                        title: title,
                        projectPath: projectPath,
                        lastActivity: modified,
                        isRunning: isRunning
                    ))
                }
                return rows
            }) ?? []

            for item in loaded {
                if let existing = byID[item.sessionID], existing.lastActivity >= item.lastActivity { continue }
                byID[item.sessionID] = item
            }
        }
        return Array(byID.values.sorted {
            $0.lastActivity != $1.lastActivity ? $0.lastActivity > $1.lastActivity : $0.id < $1.id
        }.prefix(fetchCount))
    }

    // MARK: Copilot (VS Code) chat sessions

    private func copilotSessions(after cursor: SessionPageCursor?, fetchCount: Int) -> [SessionSummary] {
        guard let root = sources.copilotWorkspaceStorage, fetchCount > 0 else { return [] }
        let fm = FileManager.default
        var files: [(url: URL, workspaceDir: URL, modified: Date)] = []
        for ws in subdirectories(of: root, fm) {
            let chatDir = ws.appendingPathComponent("chatSessions", isDirectory: true)
            for file in (try? fm.contentsOfDirectory(at: chatDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
                where file.pathExtension == "json" || file.pathExtension == "jsonl" {
                let modified = modificationDate(file)
                if let cursor, modified > cursor.lastActivity { continue }
                files.append((file, ws, modified))
            }
        }
        let sorted = files.sorted {
            $0.modified != $1.modified ? $0.modified > $1.modified : $0.url.path < $1.url.path
        }

        var seen = Set<String>()
        var results: [SessionSummary] = []
        for entry in sorted {
            if results.count >= fetchCount { break }
            let parsed = copilotCache.parsed(entry.url.path, modified: entry.modified) { parseCopilotSession(entry.url) }.record
            let sid = parsed?.sessionID ?? entry.url.deletingPathExtension().lastPathComponent
            guard !sid.isEmpty, seen.insert(sid).inserted else { continue }
            let summaryID = "\(SessionTool.copilot.rawValue):\(sid)"
            guard Self.isStrictlyAfter(entry.modified, id: summaryID, cursor: cursor) else { continue }
            let projectPath = copilotWorkspacePath(entry.workspaceDir)
            results.append(SessionSummary(
                id: summaryID,
                tool: .copilot,
                sessionID: sid,
                title: parsed?.title ?? Self.untitled,
                projectPath: projectPath,
                lastActivity: entry.modified,
                isRunning: false
            ))
        }
        return results
    }

    private func parseCopilotSession(_ url: URL) -> (sessionID: String?, title: String?) {
        func extract(from dict: [String: Any]) -> (String?, String?) {
            let sid = Self.nonEmpty(dict["sessionId"] as? String)
            let custom = Self.nonEmpty((dict["customTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines))
            var firstMsg: String?
            if custom == nil, let requests = dict["requests"] as? [[String: Any]] {
                for req in requests {
                    if let text = (req["message"] as? [String: Any])?["text"] as? String,
                       let line = Self.firstLine(of: text) {
                        firstMsg = line
                        break
                    }
                }
            }
            return (sid, custom ?? firstMsg)
        }

        if url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return (nil, nil) }
            return extract(from: dict)
        }
        var sid: String?
        var title: String?
        try? LineReader.forEachLine(in: url) { line in
            guard let record = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
            let kind = (record["kind"] as? NSNumber)?.intValue
            if kind == 0, let dict = record["v"] as? [String: Any] {
                let (s, t) = extract(from: dict)
                if let s { sid = s }
                if let t { title = t }
            } else if kind == 1, let keys = record["k"] as? [String], keys == ["customTitle"],
                      let t = Self.nonEmpty((record["v"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)) {
                title = t
            }
        }
        return (sid, title)
    }

    private func copilotWorkspacePath(_ workspaceDir: URL) -> String? {
        let wsFile = workspaceDir.appendingPathComponent("workspace.json")
        guard let data = try? Data(contentsOf: wsFile),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let folder = dict["folder"] as? String,
              let url = URL(string: folder), url.isFileURL else { return nil }
        return url.path
    }

    // MARK: OpenCode sessions

    private func opencodeSessions(after cursor: SessionPageCursor?, fetchCount: Int) -> [SessionSummary] {
        guard let dir = sources.opencodeDataDir, fetchCount > 0 else { return [] }
        let fm = FileManager.default
        let dbs = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("opencode") && $0.pathExtension == "db" }

        var byID: [String: SessionSummary] = [:]
        for dbURL in dbs {
            let loaded: [SessionSummary] = (try? SQLiteSnapshotReader.withDatabase(at: dbURL) { db in
                let tables = SQLiteSnapshotReader.tableNames(in: db)
                guard tables.contains("session") else { return [] }
                let cols = SQLiteSnapshotReader.columnNames(in: db, table: "session")
                guard cols.contains("id") else { return [] }

                let titleExpr = cols.contains("title") ? "title" : "''"
                let dirExpr = cols.contains("directory") ? "directory" : "NULL"
                let timeCol = cols.contains("time_updated") ? "time_updated" : (cols.contains("time_created") ? "time_created" : "0")
                let parentFilter = cols.contains("parent_id") ? "WHERE parent_id IS NULL OR parent_id = ''" : ""
                let sql = "SELECT id, \(titleExpr), \(dirExpr), \(timeCol) FROM session \(parentFilter) ORDER BY \(timeCol) DESC"

                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
                defer { sqlite3_finalize(stmt) }

                var rows: [SessionSummary] = []
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if rows.count >= fetchCount { break }
                    guard let idCStr = sqlite3_column_text(stmt, 0) else { continue }
                    let sid = String(cString: idCStr)
                    guard !sid.isEmpty else { continue }
                    let rawTime = sqlite3_column_double(stmt, 3)
                    let seconds = rawTime > 1e11 ? rawTime / 1000 : rawTime
                    let date = seconds > 0 ? Date(timeIntervalSince1970: seconds) : .distantPast
                    let summaryID = "\(SessionTool.opencode.rawValue):\(sid)"
                    guard Self.isStrictlyAfter(date, id: summaryID, cursor: cursor) else { continue }

                    let rawTitle = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
                    let rawDir = sqlite3_column_text(stmt, 2).map { String(cString: $0) }

                    rows.append(SessionSummary(
                        id: summaryID,
                        tool: .opencode,
                        sessionID: sid,
                        title: Self.nonEmpty(rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines)) ?? Self.untitled,
                        projectPath: Self.nonEmpty(rawDir),
                        lastActivity: date,
                        isRunning: false
                    ))
                }
                return rows
            }) ?? []

            for item in loaded {
                if let existing = byID[item.sessionID], existing.lastActivity >= item.lastActivity { continue }
                byID[item.sessionID] = item
            }
        }
        return Array(byID.values.sorted {
            $0.lastActivity != $1.lastActivity ? $0.lastActivity > $1.lastActivity : $0.id < $1.id
        }.prefix(fetchCount))
    }

    // MARK: Grok sessions

    private func grokSessions(after cursor: SessionPageCursor?, fetchCount: Int) -> [SessionSummary] {
        guard let root = sources.grokSessionsRoot, fetchCount > 0 else { return [] }
        let fm = FileManager.default
        var files: [(url: URL, modified: Date)] = []
        if let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) {
            for case let url as URL in walker where url.pathExtension == "jsonl" {
                let modified = modificationDate(url)
                if let cursor, modified > cursor.lastActivity { continue }
                files.append((url, modified))
            }
        }
        let sorted = files.sorted {
            $0.modified != $1.modified ? $0.modified > $1.modified : $0.url.path < $1.url.path
        }
        var seen = Set<String>()
        var results: [SessionSummary] = []
        for entry in sorted {
            if results.count >= fetchCount { break }
            let stem = entry.url.deletingPathExtension().lastPathComponent
            let sid = stem == "updates" ? entry.url.deletingLastPathComponent().lastPathComponent : stem
            guard !sid.isEmpty, seen.insert(sid).inserted else { continue }
            let summaryID = "\(SessionTool.grok.rawValue):\(sid)"
            guard Self.isStrictlyAfter(entry.modified, id: summaryID, cursor: cursor) else { continue }
            let parsed = parseGrokSession(entry.url)
            results.append(SessionSummary(
                id: summaryID,
                tool: .grok,
                sessionID: sid,
                title: parsed.title ?? Self.untitled,
                projectPath: parsed.cwd,
                lastActivity: entry.modified,
                isRunning: false
            ))
        }
        return results
    }

    private func parseGrokSession(_ url: URL) -> (title: String?, cwd: String?) {
        var title: String?
        var cwd: String?
        try? LineReader.forEachLine(in: url) { line in
            guard title == nil || cwd == nil,
                  let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
            if cwd == nil {
                cwd = Self.nonEmpty(obj["cwd"] as? String)
                    ?? Self.nonEmpty((obj["params"] as? [String: Any])?["cwd"] as? String)
            }
            if title == nil {
                title = Self.nonEmpty(obj["title"] as? String)
                    ?? Self.firstLine(of: (obj["params"] as? [String: Any])?["prompt"] as? String)
            }
        }
        return (title, cwd)
    }

    // MARK: Helpers

    private static let untitled = "Untitled session"

    private static func firstLine(of text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.split(separator: "\n", omittingEmptySubsequences: true).first else { return nil }
        let clean = String(first).trimmingCharacters(in: .whitespaces)
        return clean.isEmpty ? nil : String(clean.prefix(80))
    }

    private static func firstFilePath(fromJSONURIs raw: String?) -> String? {
        guard let raw, !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let uris = (try? JSONSerialization.jsonObject(with: data)) as? [String] else { return nil }
        for uri in uris {
            if let url = URL(string: uri), url.isFileURL {
                return url.path
            }
        }
        return nil
    }

    private func modificationDate(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    /// Newest `count` files; ties break on path so the choice is stable.
    private func newest(_ files: [(url: URL, modified: Date)], count: Int) -> [(url: URL, modified: Date)] {
        let sorted = files.sorted {
            $0.modified != $1.modified ? $0.modified > $1.modified : $0.url.path < $1.url.path
        }
        return Array(sorted.prefix(max(count, 0)))
    }

    private static func contains(_ data: Data, _ needle: String) -> Bool {
        data.range(of: Data(needle.utf8)) != nil
    }
}

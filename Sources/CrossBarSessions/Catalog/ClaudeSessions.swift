import Darwin
import Foundation

/// Sessions of Claude Code: its transcripts, and the records Claude Desktop keeps of the same and of its own sessions.
struct ClaudeSessions {
    /// One folder for each way of signing in to Claude Desktop.
    let desktopRoots: [URL]
    let configDir: URL
    let isProcessAlive: @Sendable (Int32) -> Bool
    let processStart: @Sendable (Int32) -> Date?
    private let recordCache = FileCache<DesktopRecord>()
    private let transcriptCache = FileCache<Transcript>()

    func candidates() -> [SessionCandidate] {
        let running = runningSessionIDs()
        let (records, archivedIDs) = desktopRecords()
        let files = SessionFiles.subdirectories(of: configDir.appendingPathComponent("projects", isDirectory: true))
            .flatMap(SessionFiles.contents)
            // A subagent's transcript can be beside that of its session.
            .filter { $0.pathExtension == "jsonl" && !$0.lastPathComponent.hasPrefix("agent-") }
        transcriptCache.keep(files.map(\.path))

        // The same id can be in two project folders. Only the newest copy counts, also when it can't be read.
        var newest: [String: (url: URL, modified: Date, host: String?)] = [:]
        for url in files {
            let id = url.deletingPathExtension().lastPathComponent, modified = SessionFiles.modificationDate(url)
            if archivedIDs.contains(id) { continue }
            // Claude Desktop copies the transcript of a session over SSH to here, into the folder `ssh-<id>`. Without a
            // record nobody knows where that session is.
            let folder = url.deletingLastPathComponent().lastPathComponent, isCopy = folder.hasPrefix("ssh-")
            let host = isCopy ? records[id]?.host ?? records[String(folder.dropFirst(4))]?.host : nil
            if isCopy, host == nil { continue }
            if let kept = newest[id], kept.modified > modified || (kept.modified == modified && kept.url.path < url.path) { continue }
            newest[id] = (url, modified, host)
        }
        let transcripts = newest.map { id, file in
            let record = records[id]
            let lastActivity = max(record?.lastActivity ?? .distantPast, file.modified)
            return SessionCandidate(lastActivity: lastActivity, path: file.url.path) { [transcriptCache] in
                transcriptCache.parsed(file.url, parse: Self.parse).record.map {
                    SessionSummary(
                        tool: .claudeCode, sessionID: id, title: record?.title ?? $0.title, projectPath: record?.cwd ?? $0.cwd,
                        lastActivity: lastActivity, isRunning: running.contains(id), host: file.host)
                }
            }
        }
        return transcripts + records.filter { newest[$0.key] == nil }.map { id, record in
            SessionCandidate(lastActivity: record.lastActivity, path: record.path) {
                SessionSummary(
                    tool: .claudeCode, sessionID: id, title: record.title ?? SessionSummary.untitled, projectPath: record.cwd,
                    lastActivity: record.lastActivity, isRunning: running.contains(id), host: record.host)
            }
        }
    }

    // MARK: Claude Desktop

    private struct DesktopRecord {
        /// Its own id. `sessionID` is Claude Code's when there is one.
        var recordID: String
        var sessionID: String
        var title: String?
        var cwd: String?
        var lastActivity: Date
        var isArchived: Bool
        /// Set when the session was started over SSH, to run on another computer.
        var host: String?
        var path: String

        /// Of two copies, the one used last counts, and at the same time the one with the lower path.
        func isBefore(_ other: Self) -> Bool {
            lastActivity != other.lastActivity ? lastActivity > other.lastActivity : path < other.path
        }
    }

    private struct RawRecord: Decodable {
        var sessionId: String
        var cliSessionId: String?
        var title: String?
        var cwd: String?
        var lastActivityAt: Double?
        var isArchived: Bool?
        var host: String?

        private enum CodingKeys: String, CodingKey {
            case sessionId, cliSessionId, title, cwd, lastActivityAt, isArchived, sshConfig
        }

        private struct SSHConfig: Decodable {
            var sshHost: String?
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            sessionId = try c.decode(String.self, forKey: .sessionId)
            cliSessionId = try? c.decode(String.self, forKey: .cliSessionId)
            title = try? c.decode(String.self, forKey: .title)
            cwd = try? c.decode(String.self, forKey: .cwd)
            lastActivityAt = try? c.decode(Double.self, forKey: .lastActivityAt)
            isArchived = try? c.decode(Bool.self, forKey: .isArchived)
            host = (try? c.decode(SSHConfig.self, forKey: .sshConfig))?.sshHost
        }
    }

    /// A record can hold a whole conversation (a few hundred kilobytes, thousands of files), so only these few fields
    /// are decoded, without building objects for the rest.
    private static func record(at url: URL) throws -> DesktopRecord? {
        let data = try Data(contentsOf: url)
        guard let raw = try? JSONDecoder().decode(RawRecord.self, from: data) else { return nil }
        return DesktopRecord(
            recordID: raw.sessionId, sessionID: SessionFiles.nonEmpty(raw.cliSessionId) ?? raw.sessionId,
            title: SessionFiles.nonEmpty(raw.title), cwd: SessionFiles.nonEmpty(raw.cwd),
            lastActivity: Date(timeIntervalSince1970: (raw.lastActivityAt ?? 0) / 1000), isArchived: raw.isArchived == true,
            host: SessionFiles.nonEmpty(raw.host), path: url.path)
    }

    /// The records by session id, and the ids of archived sessions, whose transcripts are hidden too.
    private func desktopRecords() -> (records: [String: DesktopRecord], archivedIDs: Set<String>) {
        let files = desktopRoots.flatMap(SessionFiles.subdirectories).flatMap(SessionFiles.subdirectories)
            .flatMap(SessionFiles.contents).filter { $0.lastPathComponent.hasPrefix("local_") && $0.pathExtension == "json" }
        recordCache.keep(files.map(\.path))
        var parsedCount = 0
        var newest: [String: DesktopRecord] = [:]
        for file in files {
            let (record, didParse) = recordCache.parsed(file, parse: Self.record)
            if didParse { parsedCount += 1 }
            guard let record else { continue }
            if let kept = newest[record.recordID], kept.isBefore(record) { continue }
            newest[record.recordID] = record
        }
        if parsedCount >= 50 { malloc_zone_pressure_relief(nil, 0) }
        // The newest copy decides, so an archived newest copy hides the session.
        let archived = newest.values.filter(\.isArchived)
        let records = Dictionary(newest.values.filter { !$0.isArchived }.map { ($0.sessionID, $0) }) { $0.isBefore($1) ? $0 : $1 }
        return (records, Set(archived.flatMap { [$0.recordID, $0.sessionID] }))
    }

    // MARK: Transcripts

    private struct Transcript {
        var title: String
        var cwd: String?
    }

    private static let titleMarks = ["custom-title", "summary"].map { Data($0.utf8) }
    private static let startMarks = ["cwd", "\"user\""].map { Data($0.utf8) }

    private static func parse(_ url: URL) throws -> Transcript? {
        var customTitle: String?
        var summary: String?
        var firstUser: String?
        var cwd: String?
        try LineReader.forEachLine(in: url) { line in
            // Cheap pre-filter: only lines that can carry something we want get parsed.
            let marks = cwd == nil || firstUser == nil ? titleMarks + startMarks : titleMarks
            guard marks.contains(where: { line.range(of: $0) != nil }), let object = SessionFiles.object(line) else { return }
            if cwd == nil { cwd = SessionFiles.nonEmpty(object["cwd"] as? String) }
            switch object["type"] as? String {
            case "custom-title":
                if let value = SessionFiles.nonEmpty(object["customTitle"] as? String) { customTitle = value }
            case "summary":
                if let value = SessionFiles.nonEmpty(object["summary"] as? String) { summary = value }
            case "user":
                if firstUser == nil { firstUser = SessionFiles.firstLine(of: (object["message"] as? [String: Any])?["content"] as? String) }
            default: break
            }
        }
        return Transcript(title: customTitle ?? summary ?? firstUser ?? SessionSummary.untitled, cwd: cwd)
    }

    // MARK: Running

    private func runningSessionIDs() -> Set<String> {
        let files = SessionFiles.contents(of: configDir.appendingPathComponent("sessions", isDirectory: true))
        return Set(files.filter { $0.pathExtension == "json" }.compactMap { file in
            guard let object = (try? Data(contentsOf: file)).flatMap(SessionFiles.object),
                  let pid = (object["pid"] as? NSNumber)?.int32Value, let id = object["sessionId"] as? String, isProcessAlive(pid),
                  claudeSession(object, canBelongToProcessStartedAt: processStart(pid)) else { return nil }
            return id
        })
    }
}

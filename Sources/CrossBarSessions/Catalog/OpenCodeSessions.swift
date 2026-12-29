import Foundation

/// OpenCode's sessions, without those that another session started.
struct OpenCodeSessions {
    let dataDir: URL?
    private let databases: DatabaseSessions

    init(dataDir: URL?, log: @escaping @Sendable (String) -> Void) {
        self.dataDir = dataDir
        databases = DatabaseSessions(log: log)
    }

    func candidates() -> [SessionCandidate] {
        let files = dataDir.map(SessionFiles.contents)?.filter {
            $0.lastPathComponent.hasPrefix("opencode") && $0.pathExtension == "db"
        } ?? []
        return databases.candidates(
            in: files,
            query: { db in
                let columns = try SQLiteSnapshotReader.columnNames(in: db, table: "session")
                guard columns.contains("id") else { return nil }
                let title = columns.contains("title") ? "title" : "''"
                let folder = columns.contains("directory") ? "directory" : "NULL"
                let time = ["time_updated", "time_created"].first(where: columns.contains) ?? "0"
                let filter = columns.contains("parent_id") ? "WHERE parent_id IS NULL OR parent_id = ''" : ""
                return "SELECT id, \(title), \(folder), \(time) FROM session \(filter)"
            },
            session: { row in
                guard let id = SessionFiles.nonEmpty(row.text(0)) else { return nil }
                // Milliseconds in the versions there are, seconds in case that changes.
                let time = row.number(3), seconds = time > 1e11 ? time / 1000 : time
                return SessionSummary(
                    tool: .opencode, sessionID: id, title: SessionFiles.trimmed(row.text(1)) ?? SessionSummary.untitled,
                    projectPath: SessionFiles.nonEmpty(row.text(2)),
                    lastActivity: seconds > 0 ? Date(timeIntervalSince1970: seconds) : .distantPast, isRunning: false)
            })
    }
}

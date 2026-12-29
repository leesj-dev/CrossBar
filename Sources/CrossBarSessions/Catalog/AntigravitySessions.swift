import Foundation

/// Antigravity's conversations, without those its agents have among themselves.
struct AntigravitySessions {
    let geminiHome: URL?
    private let databases: DatabaseSessions

    init(geminiHome: URL?, log: @escaping @Sendable (String) -> Void) {
        self.geminiHome = geminiHome
        databases = DatabaseSessions(log: log)
    }

    func candidates() -> [SessionCandidate] {
        guard let geminiHome else { return [] }
        var folders = SessionFiles.contents(of: geminiHome).filter { $0.lastPathComponent.hasPrefix("antigravity") }
        if !folders.contains(where: Self.hasDatabase) { folders = [geminiHome] }
        return databases.candidates(
            in: folders.filter(Self.hasDatabase).map(Self.database),
            query: { db in
                let table = "conversation_summaries"
                let columns = try SQLiteSnapshotReader.columnNames(in: db, table: table)
                guard columns.isSuperset(of: ["conversation_id", "last_modified_time"]) else { return nil }
                func value(_ column: String, or missing: String = "''") -> String { columns.contains(column) ? column : missing }
                var filters: [String] = []
                if columns.contains("nesting_depth") { filters.append("nesting_depth = 0") }
                if columns.contains("parent_conversation_id") { filters.append("parent_conversation_id = ''") }
                if columns.contains("agent_name") { filters.append("(agent_name IS NULL OR agent_name = '')") }
                return """
                SELECT conversation_id, \(value("title")), \(value("preview")), last_modified_time, \(value("workspace_uris")),
                    \(value("status")), \(value("not_fully_idle", or: "0"))
                FROM \(table) \(filters.isEmpty ? "" : "WHERE " + filters.joined(separator: " AND "))
                """
            },
            session: { row in
                guard let id = SessionFiles.nonEmpty(row.text(0)) else { return nil }
                return SessionSummary(
                    tool: .antigravity, sessionID: id,
                    title: SessionFiles.trimmed(row.text(1)) ?? SessionFiles.firstLine(of: row.text(2)) ?? SessionSummary.untitled,
                    projectPath: Self.firstFolder(row.text(4)), lastActivity: row.text(3).flatMap(Timestamp.parse) ?? .distantPast,
                    isRunning: row.text(5) == "CASCADE_RUN_STATUS_RUNNING" || row.number(6) != 0)
            })
    }

    private static func database(in folder: URL) -> URL { folder.appendingPathComponent("conversation_summaries.db") }
    private static func hasDatabase(_ folder: URL) -> Bool { FileManager.default.fileExists(atPath: database(in: folder).path) }

    private static func firstFolder(_ uris: String?) -> String? {
        let uris = uris.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? [String]
        return uris?.lazy.compactMap(URL.init(string:)).first(where: \.isFileURL)?.path
    }
}

import Foundation

/// Copilot's chats in VS Code, one folder for each workspace. A session is dated by its file.
struct CopilotSessions {
    let workspaceStorage: URL?
    private let cache = FileCache<(sessionID: String?, title: String?)>()

    func candidates() -> [SessionCandidate] {
        let files = workspaceStorage.map(SessionFiles.subdirectories)?.flatMap { workspace in
            SessionFiles.contents(of: workspace.appendingPathComponent("chatSessions", isDirectory: true))
                .filter { $0.pathExtension == "json" || $0.pathExtension == "jsonl" }.map { (url: $0, workspace: workspace) }
        } ?? []
        cache.keep(files.map(\.url.path))
        return files.map { file in
            let modified = SessionFiles.modificationDate(file.url)
            return SessionCandidate(lastActivity: modified, path: file.url.path) { [cache] in
                // It can be deleted before its page is reached.
                guard SessionFiles.exists(file.url) else { return nil }
                let parsed = cache.parsed(file.url, parse: Self.parse).record
                let id = parsed?.sessionID ?? file.url.deletingPathExtension().lastPathComponent
                guard !id.isEmpty else { return nil }
                return SessionSummary(
                    tool: .copilot, sessionID: id, title: parsed?.title ?? SessionSummary.untitled,
                    projectPath: Self.folder(of: file.workspace), lastActivity: modified, isRunning: false)
            }
        }
    }

    private static func parse(_ url: URL) throws -> (sessionID: String?, title: String?) {
        if url.pathExtension == "json" {
            return SessionFiles.object(try Data(contentsOf: url)).map(values) ?? (nil, nil)
        }
        var id: String?
        var title: String?
        // The first line holds the session as it was, and the next ones what changed.
        try SessionFiles.forEachLine(in: url) { line in
            guard let record = SessionFiles.object(line) else { return }
            let kind = (record["kind"] as? NSNumber)?.intValue
            if kind == 0, let session = record["v"] as? [String: Any] {
                let values = values(of: session)
                id = values.id ?? id
                title = values.title ?? title
            } else if kind == 1, record["k"] as? [String] == ["customTitle"] {
                title = SessionFiles.trimmed(record["v"] as? String) ?? title
            }
        }
        return (id, title)
    }

    private static func values(of session: [String: Any]) -> (id: String?, title: String?) {
        let title = SessionFiles.trimmed(session["customTitle"] as? String)
            ?? (session["requests"] as? [[String: Any]])?.lazy
            .compactMap { SessionFiles.firstLine(of: ($0["message"] as? [String: Any])?["text"] as? String) }.first
        return (SessionFiles.nonEmpty(session["sessionId"] as? String), title)
    }

    private static func folder(of workspace: URL) -> String? {
        guard let object = (try? Data(contentsOf: workspace.appendingPathComponent("workspace.json"))).flatMap(SessionFiles.object),
              let folder = object["folder"] as? String, let url = URL(string: folder), url.isFileURL else { return nil }
        return url.path
    }
}

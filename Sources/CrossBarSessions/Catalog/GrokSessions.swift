import Foundation

/// Grok's sessions, named by their file or, for `updates.jsonl`, by its folder. A session is dated by its file.
struct GrokSessions {
    let root: URL?
    private let cache = FileCache<(title: String?, cwd: String?)>()

    func candidates() -> [SessionCandidate] {
        let files = root.map(SessionFiles.tree)?.filter { $0.pathExtension == "jsonl" } ?? []
        cache.keep(files.map(\.path))
        return files.compactMap { file in
            let name = file.deletingPathExtension().lastPathComponent
            let id = name == "updates" ? file.deletingLastPathComponent().lastPathComponent : name
            guard !id.isEmpty else { return nil }
            let modified = SessionFiles.modificationDate(file)
            return SessionCandidate(lastActivity: modified, path: file.path) { [cache] in
                // It can be deleted before its page is reached.
                guard SessionFiles.exists(file) else { return nil }
                let parsed = cache.parsed(file, parse: Self.parse).record
                return SessionSummary(
                    tool: .grok, sessionID: id, title: parsed?.title ?? SessionSummary.untitled, projectPath: parsed?.cwd,
                    lastActivity: modified, isRunning: false)
            }
        }
    }

    private static func parse(_ url: URL) throws -> (title: String?, cwd: String?) {
        var title: String?
        var cwd: String?
        try SessionFiles.forEachLine(in: url) { line in
            guard let object = SessionFiles.object(line) else { return }
            let parameters = object["params"] as? [String: Any]
            cwd = cwd ?? SessionFiles.nonEmpty(object["cwd"] as? String) ?? SessionFiles.nonEmpty(parameters?["cwd"] as? String)
            title = title ?? SessionFiles.nonEmpty(object["title"] as? String) ?? SessionFiles.firstLine(of: parameters?["prompt"] as? String)
            if title != nil, cwd != nil { throw StopReading() }
        }
        return (title, cwd)
    }
}

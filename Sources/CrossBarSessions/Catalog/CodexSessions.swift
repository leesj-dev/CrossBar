import Foundation

/// Codex's rollouts. A session is dated by its file.
struct CodexSessions {
    let home: URL
    let openPaths: @Sendable () -> Set<String>
    private let rolloutCache = FileCache<(id: String, cwd: String?)>()
    private let nameCache = FileCache<[String: String]>()

    func candidates() -> [SessionCandidate] {
        let folder = home.appendingPathComponent("sessions", isDirectory: true).resolvingSymlinksInPath()
        let files = SessionFiles.tree(folder).filter {
            let name = $0.lastPathComponent
            return name.hasPrefix("rollout-") && (name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst"))
        }
        rolloutCache.keep(files.map(\.path))
        guard !files.isEmpty else { return [] }
        let names = nameCache.parsed(home.appendingPathComponent("session_index.jsonl"), parse: Self.threadNames).record ?? [:]
        let open = Set(openPaths().map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path })
        return files.map { file in
            let modified = SessionFiles.modificationDate(file)
            return SessionCandidate(lastActivity: modified, path: file.path) { [rolloutCache] in
                rolloutCache.parsed(file, parse: Self.meta).record.map {
                    SessionSummary(
                        tool: .codex, sessionID: $0.id, title: names[$0.id] ?? SessionSummary.untitled, projectPath: $0.cwd,
                        lastActivity: modified, isRunning: open.contains(file.resolvingSymlinksInPath().path))
                }
            }
        }
    }

    /// Reads only the first line of a rollout.
    private static func meta(_ url: URL) throws -> (id: String, cwd: String?)? {
        var meta: (id: String, cwd: String?)?
        try SessionFiles.forEachLine(in: url) { line in
            if let object = SessionFiles.object(line), object["type"] as? String == "session_meta",
               let payload = object["payload"] as? [String: Any], let id = payload["id"] as? String, !id.isEmpty {
                meta = (id, payload["cwd"] as? String)
            }
            throw StopReading()
        }
        return meta
    }

    /// The last `thread_name` of each id.
    private static func threadNames(_ index: URL) throws -> [String: String] {
        var names: [String: String] = [:]
        try SessionFiles.forEachLine(in: index) { line in
            guard let object = SessionFiles.object(line),
                  let id = object["id"] as? String, let name = object["thread_name"] as? String else { return }
            names[id] = name
        }
        return names
    }
}

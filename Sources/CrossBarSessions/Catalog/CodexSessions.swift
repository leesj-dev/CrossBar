import Foundation

/// Codex's rollouts, without those of subagents. A session is dated by its file.
struct CodexSessions {
    let home: URL
    let openPaths: @Sendable () -> Set<String>
    private let rollouts: CodexRollouts
    private let nameCache = FileCache<[String: String]>()

    init(home: URL, openPaths: @escaping @Sendable () -> Set<String>) {
        self.home = home
        self.openPaths = openPaths
        rollouts = CodexRollouts(home: home)
    }

    func candidates() -> [SessionCandidate] {
        let files = rollouts.files(in: "sessions")
        rollouts.keep(files)
        guard !files.isEmpty else { return [] }
        let names = nameCache.parsed(home.appendingPathComponent("session_index.jsonl"), parse: Self.threadNames).record ?? [:]
        let open = Set(openPaths().map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path })
        return files.map { file in
            let modified = SessionFiles.modificationDate(file)
            return SessionCandidate(lastActivity: modified, path: file.path) { [rollouts] in
                guard let meta = rollouts.meta(file), !meta.isSubagent else { return nil }
                return SessionSummary(
                    tool: .codex, sessionID: meta.id, title: names[meta.id] ?? SessionSummary.untitled, projectPath: meta.cwd,
                    lastActivity: modified, isRunning: open.contains(file.resolvingSymlinksInPath().path))
            }
        }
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

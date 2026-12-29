import Foundation

/// What the first lines of Codex's rollouts tell. A file is read again only when it changed.
public struct CodexRollouts: Sendable {
    struct Meta: Sendable {
        var id: String
        var cwd: String?
        /// Codex started it for another session, as for a review of what needs approval.
        var isSubagent: Bool
        /// The session that started a subagent.
        var parent: String?
    }

    let home: URL
    private let cache = FileCache<Meta>()

    public init(home: URL) { self.home = home }

    /// The session that started each subagent, archived ones too, by lowercased ids.
    public func parents() -> [String: String] {
        let files = files(in: "sessions") + files(in: "archived_sessions")
        keep(files)
        return Dictionary(files.lazy.compactMap(meta).compactMap { meta in
            meta.parent.map { (meta.id.lowercased(), $0.lowercased()) }
        }) { first, _ in first }
    }

    func files(in folder: String) -> [URL] {
        SessionFiles.tree(home.appendingPathComponent(folder, isDirectory: true).resolvingSymlinksInPath()).filter {
            let name = $0.lastPathComponent
            return name.hasPrefix("rollout-") && (name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst"))
        }
    }

    /// Forgets the other files.
    func keep(_ files: [URL]) { cache.keep(files.map(\.path)) }

    func meta(_ file: URL) -> Meta? { cache.parsed(file, parse: Self.parse).record }

    private static func parse(_ url: URL) throws -> Meta? {
        var meta: Meta?
        try SessionFiles.forEachLine(in: url) { line in
            if let object = SessionFiles.object(line), object["type"] as? String == "session_meta",
               let payload = object["payload"] as? [String: Any], let id = payload["id"] as? String, !id.isEmpty {
                let subagent = (payload["source"] as? [String: Any])?["subagent"]
                let isSubagent = subagent != nil || ["subagent", "guardian_review"].contains(payload["thread_source"] as? String)
                // Earlier versions name the parent only within the source.
                let spawn = (subagent as? [String: Any])?["thread_spawn"] as? [String: Any]
                let parent = SessionFiles.nonEmpty(payload["parent_thread_id"] as? String)
                    ?? SessionFiles.nonEmpty(spawn?["parent_thread_id"] as? String)
                meta = Meta(id: id, cwd: payload["cwd"] as? String, isSubagent: isSubagent, parent: isSubagent ? parent : nil)
            }
            throw StopReading()
        }
        return meta
    }
}

import Foundation

/// Antigravity runs each subagent and workflow agent as a conversation of its own, with its own history and
/// usage. `invoke_subagent` records them as `brain/<parent>/.system_generated/subagents/<child>.json`, while
/// `run_workflow` logs them in `brain/<parent>/.system_generated/tasks/task-*.log` as `- [agent:...] ... (<uuid>)`.
public enum AntigravitySubagents {
    /// The lowercased ids of the conversations the parent started as subagents or workflow agents, sorted.
    public static func childIDs(of parentID: String, geminiHome: URL) -> [String] {
        let workflowAgentUUID = /\(([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})\)/
        let systemDir = geminiHome
            .appendingPathComponent("antigravity/brain", isDirectory: true)
            .appendingPathComponent(parentID, isDirectory: true)
            .appendingPathComponent(".system_generated", isDirectory: true)

        var ids: Set<String> = []
        let subagentsDir = systemDir.appendingPathComponent("subagents", isDirectory: true)
        if let names = try? FileManager.default.contentsOfDirectory(atPath: subagentsDir.path) {
            for name in names where name.hasSuffix(".json") {
                ids.insert(String(name.dropLast(".json".count)).lowercased())
            }
        }

        let tasksDir = systemDir.appendingPathComponent("tasks", isDirectory: true)
        if let names = try? FileManager.default.contentsOfDirectory(atPath: tasksDir.path) {
            for name in names where name.hasSuffix(".log") {
                let logURL = tasksDir.appendingPathComponent(name)
                guard let content = try? String(contentsOf: logURL, encoding: .utf8) else { continue }
                for line in content.split(whereSeparator: \.isNewline) where line.hasPrefix("- [agent:") {
                    if let match = line.firstMatch(of: workflowAgentUUID) {
                        let id = String(match.1).lowercased()
                        if id != parentID.lowercased() {
                            ids.insert(id)
                        }
                    }
                }
            }
        }

        return ids.sorted()
    }
}

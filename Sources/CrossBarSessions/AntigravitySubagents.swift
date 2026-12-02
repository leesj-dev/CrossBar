import Foundation

/// Antigravity runs each subagent as a conversation of its own, with its own history and usage. The parent
/// records them as `brain/<parent>/.system_generated/subagents/<child>.json`.
public enum AntigravitySubagents {
    /// The lowercased ids of the conversations the parent started as subagents, sorted.
    public static func childIDs(of parentID: String, geminiHome: URL) -> [String] {
        let directory = geminiHome
            .appendingPathComponent("antigravity/brain", isDirectory: true)
            .appendingPathComponent(parentID, isDirectory: true)
            .appendingPathComponent(".system_generated/subagents", isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        return names
            .filter { $0.hasSuffix(".json") }
            .map { String($0.dropLast(".json".count)).lowercased() }
            .sorted()
    }
}

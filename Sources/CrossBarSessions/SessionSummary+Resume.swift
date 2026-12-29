import Foundation

extension SessionSummary {
    public var resumeCommand: String {
        // The id comes from a file name or from another Mac, so anything but a plain word is quoted for the shell.
        let isPlain = !sessionID.isEmpty && sessionID.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
        let sessionID = isPlain ? sessionID : Self.quoted(sessionID)
        let command = switch tool {
        case .claudeCode: "claude --resume \(sessionID)"
        case .codex: "codex resume \(sessionID)"
        case .antigravity: "open -a Antigravity"
        case .copilot: "code ."
        case .opencode: "opencode --session \(sessionID)"
        case .grok: "grok --resume \(sessionID)"
        }
        guard let projectPath else { return command }
        let path = Self.quoted(projectPath)
        switch tool {
        case .antigravity:
            return "open -a Antigravity \(path)"
        case .copilot:
            return "code \(path)"
        case .claudeCode, .codex, .opencode, .grok:
            return "cd \(path) && \(command)"
        }
    }

    private static func quoted(_ value: String) -> String { "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'" }
}

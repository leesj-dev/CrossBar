import CrossBarSessions
import CrossBarUsage

extension SessionTool {
    /// The tool as the usage history names it, which is also the name of its icon.
    var harness: Harness {
        switch self {
        case .claudeCode: .claude
        case .codex: .codex
        case .antigravity: .antigravity
        case .copilot: .copilot
        case .opencode: .opencode
        case .grok: .grok
        }
    }
}

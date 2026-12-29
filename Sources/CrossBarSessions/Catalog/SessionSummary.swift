import Foundation

public enum SessionTool: String, Sendable, CaseIterable {
    case claudeCode
    case codex
    case antigravity
    case copilot
    case opencode
    case grok

    public var label: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        case .copilot: "Copilot"
        case .opencode: "OpenCode"
        case .grok: "Grok"
        }
    }
}

/// Another Mac that has a session.
public struct SessionDevice: Equatable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public struct SessionSummary: Identifiable, Equatable, Sendable {
    /// The same on every Mac that has the session.
    public let id: String
    public let tool: SessionTool
    public let sessionID: String
    public let title: String
    public let projectPath: String?
    public let lastActivity: Date
    public let isRunning: Bool
    /// Nil on this Mac.
    public let device: SessionDevice?

    public init(tool: SessionTool, sessionID: String, title: String, projectPath: String?,
                lastActivity: Date, isRunning: Bool, device: SessionDevice? = nil) {
        id = "\(tool.rawValue):\(sessionID)"
        self.tool = tool
        self.sessionID = sessionID
        self.title = title
        self.projectPath = projectPath
        self.lastActivity = lastActivity
        self.isRunning = isRunning
        self.device = device
    }
}

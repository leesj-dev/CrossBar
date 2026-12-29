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
    /// The title of a session that has none.
    public static let untitled = "Untitled session"

    /// The same on every Mac that has the session.
    public let id: String
    public let tool: SessionTool
    public let sessionID: String
    public var title: String
    public let projectPath: String?
    public var lastActivity: Date
    public let isRunning: Bool
    /// Nil on this Mac.
    public var device: SessionDevice?
    /// The SSH host it runs on, by the name it was started with. The Mac that has the session here only started it.
    public let host: String?

    public init(tool: SessionTool, sessionID: String, title: String, projectPath: String?,
                lastActivity: Date, isRunning: Bool, device: SessionDevice? = nil, host: String? = nil) {
        id = "\(tool.rawValue):\(sessionID)"
        self.tool = tool
        self.sessionID = sessionID
        self.title = title
        self.projectPath = projectPath
        self.lastActivity = lastActivity
        self.isRunning = isRunning
        self.device = device
        self.host = host
    }
}

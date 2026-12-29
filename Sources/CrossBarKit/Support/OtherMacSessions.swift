import CrossBarLink
import CrossBarSessions
import Foundation

/// The newest sessions of another Mac, as far as they are known here.
struct OtherMacSessions: Equatable {
    var isOnline: Bool
    /// How many it told, with those of tools that only a newer CrossBar knows.
    var told: Int
    var sessions: [SessionSummary]
}

extension LinkSession {
    init(_ session: SessionSummary) {
        self.init(
            tool: session.tool.rawValue, id: session.sessionID, title: session.title, folder: session.projectPath,
            lastActivity: Int(session.lastActivity.timeIntervalSince1970), isRunning: session.isRunning)
    }

    /// Nil for a tool that only a newer CrossBar knows. Nobody knows what still runs on a Mac that is off.
    func summary(on device: SessionDevice, isOnline: Bool) -> SessionSummary? {
        SessionTool(rawValue: tool).map {
            SessionSummary(
                tool: $0, sessionID: id, title: title, projectPath: folder,
                lastActivity: Date(timeIntervalSince1970: TimeInterval(lastActivity)), isRunning: isRunning && isOnline, device: device)
        }
    }
}

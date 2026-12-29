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
            lastActivity: Int(session.lastActivity.timeIntervalSince1970), isRunning: session.isRunning,
            host: session.host)
    }

    /// Nil for a tool that only a newer CrossBar knows. Nobody knows what still runs on a Mac that is off.
    func summary(on device: SessionDevice, isOnline: Bool) -> SessionSummary? {
        SessionTool(rawValue: tool).map {
            SessionSummary(
                tool: $0, sessionID: id, title: title, projectPath: folder,
                lastActivity: Date(timeIntervalSince1970: TimeInterval(lastActivity)), isRunning: isRunning && isOnline, device: device,
                host: host)
        }
    }
}

extension SessionSummary {
    func isNewer(than other: SessionSummary) -> Bool {
        lastActivity != other.lastActivity ? lastActivity > other.lastActivity : id < other.id
    }

    /// The sessions of all the Macs, newest first and each of them once, on the device where it is.
    ///
    /// A session that went on elsewhere, or was copied, is where it was used last. One that runs over SSH is known to the
    /// Mac that started it and to its host, if that is one of the Macs, and belongs to the host. A session both know tells
    /// which Mac a host name stands for, so the host's other sessions are found too when only the starter lists them.
    static func joined(_ told: [SessionSummary]) -> [SessionSummary] {
        struct Host: Hashable {
            /// The name can mean another computer on each Mac.
            var usedOn: String?
            var name: String
        }

        var copies: [String: [SessionSummary]] = [:]
        var ids: [String] = []
        for session in told.sorted(by: { $0.isNewer(than: $1) }) {
            if copies[session.id] == nil { ids.append(session.id) }
            copies[session.id, default: []].append(session)
        }
        var macs: [Host: SessionDevice?] = [:]
        var joined: [SessionSummary] = ids.compactMap { id in
            guard let all = copies[id], var session = all.first(where: { $0.host == nil }) ?? all.first else { return nil }
            guard session.host == nil, let started = all.first(where: { $0.host != nil }) else { return session }
            for copy in all {
                guard let name = copy.host else { continue }
                let host = Host(usedOn: copy.device?.id, name: name)
                if macs[host] == nil { macs[host] = .some(session.device) }
            }
            // The app that started it names it.
            if started.title != untitled { session.title = started.title }
            session.lastActivity = max(session.lastActivity, started.lastActivity)
            return session
        }
        for index in joined.indices {
            guard let name = joined[index].host else { continue }
            let usedOn = joined[index].device?.id
            joined[index].device = macs[Host(usedOn: usedOn, name: name)]
                ?? SessionDevice(id: "ssh:\(usedOn ?? ""):\(name)", name: name.split(separator: "@").last.map(String.init) ?? name)
        }
        return joined.sorted { $0.isNewer(than: $1) }
    }
}

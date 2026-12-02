import CrossBarSessions
import CrossBarUsage
import Foundation

/// What a session row shows about its usage: list-price cost, tokens and the model of its latest turn.
struct SessionUsageSummary: Equatable {
    /// Nil when no request of the session could be priced.
    let cost: Double?
    /// Some request of the session could not be priced, so `cost` leaves it out.
    let isPartial: Bool
    let tokens: Int
    let lastModel: String?

    init(_ usage: SessionUsage) {
        cost = usage.pricedRequests > 0 ? usage.cost : nil
        isPartial = usage.pricedRequests > 0 && usage.pricedRequests < usage.requests
        self.tokens = usage.tokens.total
        self.lastModel = usage.lastModel
    }

    static func key(for session: SessionSummary) -> String {
        let tool = switch session.tool {
        case .claudeCode: "claude"
        case .codex: "codex"
        case .antigravity: "antigravity"
        case .copilot: "copilot"
        case .opencode: "opencode"
        case .grok: "grok"
        }
        return "\(tool):\(session.sessionID.lowercased())"
    }

    var costText: String? {
        cost.map { ModelsFormat.cost($0) + (isPartial ? "+" : "") }
    }

    var tokensText: String {
        MetricFormatter.number(Double(tokens), kind: .count, style: .row)
    }

    var modelText: String? {
        lastModel.map { ModelIdentity.displayName(ModelIdentity.id($0)) }
    }

    /// `$4.12 · 12.4M · Opus 4.8`; a cost under a cent is `<$0.01`, an unknown one is left out.
    var text: String {
        var parts: [String] = []
        if let costText { parts.append(costText) }
        parts.append(tokensText + " tokens")
        if let modelText { parts.append(modelText) }
        return parts.joined(separator: " · ")
    }
}

extension UsageHistoryStore {
    /// The session's usage from the last history collection; nil when its history has no usage.
    /// An Antigravity session counts the subagent conversations it started, each of which has usage of its own.
    func sessionUsage(
        for session: SessionSummary,
        geminiHome: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini", isDirectory: true)
    ) -> SessionUsageSummary? {
        let children = session.tool == .antigravity
            ? AntigravitySubagents.childIDs(of: session.sessionID, geminiHome: geminiHome)
                .map { "antigravity:\($0)" }
            : []
        return cachedSessionUsage(forKey: SessionUsageSummary.key(for: session), including: children)
    }
}

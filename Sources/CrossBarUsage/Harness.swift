import Foundation

public enum Harness: String, Codable, Sendable, CaseIterable {
    case claude
    case codex
    case antigravity
    case copilot
    case opencode
    case grok

    public var displayName: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        case .copilot: "Copilot"
        case .opencode: "OpenCode"
        case .grok: "Grok"
        }
    }
}

public struct TokenCounts: Codable, Hashable, Sendable {
    public var input: Int
    public var output: Int
    public var cacheRead: Int
    public var cacheWrite: Int

    public static let zero = TokenCounts()

    public init(input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
    }

    public var total: Int { input + output + cacheRead + cacheWrite }

    private enum CodingKeys: String, CodingKey { case input, output, cacheRead, cacheWrite }

    public static func + (lhs: TokenCounts, rhs: TokenCounts) -> TokenCounts {
        TokenCounts(
            input: lhs.input + rhs.input,
            output: lhs.output + rhs.output,
            cacheRead: lhs.cacheRead + rhs.cacheRead,
            cacheWrite: lhs.cacheWrite + rhs.cacheWrite)
    }

    public static func += (lhs: inout TokenCounts, rhs: TokenCounts) { lhs = lhs + rhs }
}

public struct UsageEvent: Codable, Hashable, Sendable {
    /// 64-character lowercase hex SHA-256.
    public var id: String
    public var harness: Harness
    public var timestamp: Date
    /// Model name exactly as written in the log.
    public var model: String
    public var tokens: TokenCounts
    /// USD; nil when the request could not be priced.
    public var cost: Double?
    /// `harness:id` when the event belongs to a known session.
    public var sessionKey: String?

    public init(id: String, harness: Harness, timestamp: Date, model: String, tokens: TokenCounts,
                cost: Double? = nil, sessionKey: String? = nil) {
        self.id = id
        self.harness = harness
        self.timestamp = timestamp
        self.model = model
        self.tokens = tokens
        self.cost = cost
        self.sessionKey = sessionKey
    }
}

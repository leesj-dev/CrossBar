import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit
@testable import CrossBarServer

/// What saved layouts, snapshots and the limit history name a provider's readings by. A change here loses them.
@MainActor
final class ProviderContractTests: XCTestCase {
    /// The descriptor ids after the account's, with the label each reading is saved under.
    private func metrics(_ account: Account) -> [String] {
        account.metricDescriptors.map { descriptor in
            XCTAssertEqual(descriptor.id, "\(account.cardID).\(descriptor.key)")
            XCTAssertEqual(descriptor.cardID, account.cardID)
            return "\(descriptor.key): \(descriptor.metricLabel)"
        }
    }

    func testEveryProvidersMetricsKeepTheirIdsLabelsAndOrder() {
        let expected: [ProviderKind: [String]] = [
            .claude: [
                "session: Session", "weekly: Weekly", "sonnet: Sonnet", "fable: Fable", "extra: Extra usage spent",
                "rateLimitResets: Rate Limit Resets"
            ],
            .codex: [
                "session: Session", "weekly: Weekly", "spark: Spark", "sparkWeekly: Spark Weekly", "credits: Credits",
                "creditLimit: Credit Limit", "rateLimitResets: Rate Limit Resets"
            ],
            .cursor: [
                "usage: Total usage", "auto: Cursor Models", "api: Other Models", "onDemand: On-demand", "grokBot: Grok Bot usage",
                "requests: Requests", "credits: Credits"
            ],
            .amp: ["agent: Agent Usage", "orbHours: Orb Hours", "free: Amp Free", "credits: Individual Credits"],
            .antigravity: [
                "geminiPro: Session", "geminiWeekly: Weekly", "argonWeekly: Argon Weekly", "claude: Claude", "claudeWeekly: Claude Weekly"
            ],
            .capy: ["credits: Credits", "reviewCredits: Reviews", "machineMinutes: Minutes"],
            .copilot: ["premium: Credits", "extra: Extra Usage", "chat: Chat", "completions: Completions"],
            .devin: ["daily: Daily quota", "weekly: Weekly quota", "extra: Extra usage balance"],
            .grok: ["weekly: Weekly limit", "payAsYouGo: Pay as you go"],
            .muse: ["session: Session", "weekly: Weekly"],
            .ollama: ["session: Session", "weekly: Weekly", "monthly: Monthly", "purchasedCredits: Purchased Credits"],
            .opencodeGo: ["session: Session", "weekly: Weekly", "monthly: Monthly"],
            .openrouter: ["balance: Balance", "keyLimit: Key Limit", "budget: Budget", "freeRequests: Free Requests"],
            .vercel: ["session: Session", "monthly: Monthly", "credits: AI Gateway Credits"],
            .zai: ["session: Session", "weekly: Weekly", "webSearches: Web Searches", "rateLimitResets: Rate Limit Resets"]
        ]
        for kind in ProviderKind.allCases {
            XCTAssertEqual(metrics(Account(kind: kind, label: "Work")), expected[kind], kind.rawValue)
        }
        XCTAssertEqual(
            metrics(Account(kind: .copilot, label: "acme", organization: "acme")), ["orgCredits: Org Credits", "orgSpend: Org Spend"]
        )
    }

    func testEveryProvidersMenuBarKeepsItsLimits() {
        let sessionAndWeekly = [["session", "weekly"]]
        let expected: [ProviderKind: [[String]]] = [
            .claude: sessionAndWeekly, .codex: sessionAndWeekly, .muse: sessionAndWeekly, .ollama: sessionAndWeekly,
            .opencodeGo: sessionAndWeekly, .zai: sessionAndWeekly,
            .cursor: [["usage"], ["requests"], ["auto", "api"]],
            .amp: [["agent", "free"], ["credits"]],
            .antigravity: [["geminiPro", "geminiWeekly"], ["claude", "claudeWeekly"], ["argonWeekly"]],
            .copilot: [["premium"], ["orgCredits", "orgSpend"]],
            .devin: [["daily", "weekly"]],
            .grok: [["weekly"]],
            .openrouter: [["balance", "keyLimit"]],
            .vercel: [["session", "monthly"]],
            .capy: [["credits"]]
        ]
        for kind in ProviderKind.allCases {
            XCTAssertEqual(kind.menuBarKeySets, expected[kind], kind.rawValue)
        }
    }

    /// The limit history saves a plan by its name, and the burn rate looks the name's multiples up.
    func testThePlanNamesTheHistoryStoresHaveTheirMultiples() throws {
        func claude(_ type: String, _ tier: String) throws -> String? {
            let json = #"{"account":{"uuid":"a"},"organization":{"uuid":"o","organization_type":"\#(type)","rate_limit_tier":"\#(tier)"}}"#
            return ClaudeUsageMapper.formatLivePlan(profile: try JSONDecoder().decode(ClaudeAccountProfile.self, from: Data(json.utf8)))
        }
        let plans: [(kind: ProviderKind, name: String?, expected: String, multiples: [Double])] = [
            (.claude, try claude("claude_pro", "default_claude_ai"), "Pro", [1, 1]),
            (.claude, try claude("claude_max", "default_claude_max_5x"), "Max", [5, 5]),
            (.claude, try claude("claude_max", "default_claude_max_20x"), "Ultra", [0, 10]),
            (.claude, try claude("claude_team", "default_claude_ai"), "Team", [1.25, 1]),
            (.claude, try claude("claude_team", "default_claude_max_5x"), "Team 5x", [6.25, 5]),
            (.codex, CodexUsageMapper.formatCodexPlan("plus"), "Plus", [1, 1]),
            (.codex, CodexUsageMapper.formatCodexPlan("team"), "Standard", [1, 1]),
            (.codex, CodexUsageMapper.formatCodexPlan("self_serve_business_prolite"), "Premium", [0, 10]),
            (.codex, CodexUsageMapper.formatCodexPlan("prolite"), "Pro 100", [0, 10]),
            (.codex, CodexUsageMapper.formatCodexPlan("pro"), "Pro 200", [0, 20]),
            (.codex, CodexUsageMapper.formatCodexPlan("promax"), "Pro 500", [0, 50])
        ]
        for plan in plans {
            XCTAssertEqual(plan.name, plan.expected)
            let multiples = try XCTUnwrap(BurnRate.multiples(provider: plan.kind.rawValue, plan: plan.expected), plan.expected)
            XCTAssertEqual([multiples.session, multiples.weekly], plan.multiples, plan.expected)
        }
    }

    func testEveryProviderHasAMarkOnTheWebPage() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let marks = try String(contentsOf: root.appendingPathComponent("web/src/marks.ts"), encoding: .utf8)
        for kind in ProviderKind.allCases {
            XCTAssertNotNil(marks.range(of: "(?m)^  \(kind.rawValue):\\s*'<svg ", options: .regularExpression), kind.rawValue)
        }
    }
}

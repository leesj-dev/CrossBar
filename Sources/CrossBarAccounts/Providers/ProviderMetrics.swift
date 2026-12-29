import Foundation

extension Account {
    var metricDescriptors: [MetricDescriptor] {
        let card = AccountCard(account: self)
        return switch kind {
        case .claude: ClaudeMetrics.descriptors(for: card)
        case .codex: CodexMetrics.descriptors(for: card)
        case .cursor: CursorMetrics.descriptors(for: card)
        case .amp: AmpMetrics.descriptors(for: card)
        case .antigravity: AntigravityMetric.descriptors(for: card)
        case .capy: CapyMetrics.descriptors(for: card)
        case .copilot: CopilotMetrics.descriptors(for: card)
        case .devin: DevinMetrics.descriptors(for: card)
        case .grok: GrokMetrics.descriptors(for: card)
        case .muse: MuseMetrics.descriptors(for: card)
        case .ollama: OllamaMetrics.descriptors(for: card)
        case .opencodeGo: OpenCodeMetrics.descriptors(for: card)
        case .openrouter: OpenRouterMetrics.descriptors(for: card)
        case .vercel: VercelMetrics.descriptors(for: card)
        case .zai: ZAIMetrics.descriptors(for: card)
        }
    }
}

extension ProviderKind {
    /// Candidate limit key sets an account shows in the menu bar, top to bottom.
    /// The first set that has at least one reading is used.
    package var menuBarKeySets: [[String]] {
        switch self {
        case .claude: ClaudeMetrics.menuBarKeySets
        case .codex: CodexMetrics.menuBarKeySets
        case .cursor: CursorMetrics.menuBarKeySets
        case .amp: AmpMetrics.menuBarKeySets
        case .antigravity: AntigravityMetric.menuBarKeySets
        case .capy: CapyMetrics.menuBarKeySets
        case .copilot: CopilotMetrics.menuBarKeySets
        case .devin: DevinMetrics.menuBarKeySets
        case .grok: GrokMetrics.menuBarKeySets
        case .muse: MuseMetrics.menuBarKeySets
        case .ollama: OllamaMetrics.menuBarKeySets
        case .opencodeGo: OpenCodeMetrics.menuBarKeySets
        case .openrouter: OpenRouterMetrics.menuBarKeySets
        case .vercel: VercelMetrics.menuBarKeySets
        case .zai: ZAIMetrics.menuBarKeySets
        }
    }
}

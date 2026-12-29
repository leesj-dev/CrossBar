import Foundation

/// Makes the accounts' runtimes, with what they share.
@MainActor
package struct ProviderCatalog {
    let http: any HTTPClient
    let now: () -> Date
    let claudeSessions: ClaudeSessions
    package let codexClaims: CodexUnsettledClaims
    let antigravityUsage: AntigravityUsageSource.Usage
    package let renewals = TokenRenewals()

    package init(
        http: any HTTPClient, now: @escaping () -> Date = Date.init, claudeSessions: ClaudeSessions = ClaudeSessions(),
        codexClaims: CodexUnsettledClaims = CodexUnsettledClaims(), antigravityUsage: @escaping AntigravityUsageSource.Usage
    ) {
        self.http = http
        self.now = now
        self.claudeSessions = claudeSessions
        self.codexClaims = codexClaims
        self.antigravityUsage = antigravityUsage
    }

    package func runtime(for account: Account, vault: any CredentialVault) -> AccountRuntime {
        let signIn = AccountSignIn(account: account, vault: vault, http: http, now: now, renewals: renewals)
        return AccountRuntime(signIn: signIn, source: source(for: signIn))
    }

    private func source(for signIn: AccountSignIn) -> any UsageSource {
        switch signIn.account.kind {
        case .claude: ClaudeUsageSource(signIn: signIn, sessions: claudeSessions)
        case .codex: CodexUsageSource(signIn: signIn, unsettledClaims: codexClaims)
        case .cursor: CursorUsageSource(signIn: signIn)
        case .amp: AmpUsageSource(signIn: signIn)
        case .antigravity: AntigravityUsageSource(usage: antigravityUsage)
        case .capy: CapyUsageSource(signIn: signIn)
        case .copilot: CopilotUsageSource(signIn: signIn)
        case .devin: DevinUsageSource(signIn: signIn)
        case .grok: GrokUsageSource(signIn: signIn)
        case .muse: MuseUsageSource(signIn: signIn)
        case .ollama: OllamaUsageSource(signIn: signIn)
        case .opencodeGo: OpenCodeUsageSource(signIn: signIn)
        case .openrouter: OpenRouterUsageSource(signIn: signIn)
        case .vercel: VercelUsageSource(signIn: signIn)
        case .zai: ZAIUsageSource(signIn: signIn)
        }
    }
}

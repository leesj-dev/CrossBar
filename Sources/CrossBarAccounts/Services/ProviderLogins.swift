import Foundation

/// Makes the sign-ins of all providers.
package struct ProviderLogins {
    let http: any HTTPClient
    /// Made for each sign-in, since the user can install the tool while CrossBar runs.
    let antigravityCLI: () -> AntigravityCLI

    package init(http: any HTTPClient, antigravityCLI: @escaping () -> AntigravityCLI) {
        self.http = http
        self.antigravityCLI = antigravityCLI
    }

    package func login(for kind: ProviderKind, method: ProviderAuthMethod, organization: String, domain: GitHubDomain) -> any ProviderLogin {
        if method == .organizationToken { return CopilotOrganizationLogin(organization: organization, http: http) }
        return switch kind {
        case .claude: ClaudeLogin(http: http)
        case .codex: CodexLogin(http: http)
        case .cursor: CursorLogin(http: http)
        case .amp: AmpLogin(http: http)
        case .antigravity: AntigravityLogin(cli: antigravityCLI())
        case .copilot: CopilotLogin(domain: domain, http: http)
        case .devin: DevinLogin(http: http)
        case .grok: GrokLogin(http: http)
        case .muse: MuseLogin(http: http)
        case .opencodeGo where method == .oauth: OpenCodeLogin(http: http)
        case .ollama, .opencodeGo, .openrouter, .zai: APIKeyLogin(kind: kind, http: http)
        }
    }
}

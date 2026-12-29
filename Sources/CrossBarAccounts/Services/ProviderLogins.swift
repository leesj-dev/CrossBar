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

    /// A Vercel account signing in again keeps the team its saved sign-in reads.
    package static func keepingTeam(of credential: AccountCredential?, in login: any ProviderLogin) throws -> any ProviderLogin {
        guard var vercel = login as? VercelLogin else { return login }
        vercel.savedTeamID = try VercelLogin.savedTeam(in: credential)
        return vercel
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
        case .vercel where method == .oauth: VercelLogin(http: http)
        case .capy, .ollama, .opencodeGo, .openrouter, .vercel, .zai: APIKeyLogin(kind: kind, http: http)
        }
    }
}

import Foundation

struct CopilotUsageSource: UsageSource {
    let signIn: AccountSignIn

    func read(_ credential: AccountCredential) async throws -> ProviderUsage {
        if let organization = signIn.account.organization {
            guard case .apiKey(let token) = credential else { throw ProviderError.invalidResponse }
            return ProviderUsage(plan: nil, lines: try await CopilotUsageClient(http: signIn.http).organizationUsage(organization, token: token))
        }
        guard case .oauth(let tokens) = credential else { throw ProviderError.invalidResponse }
        guard let domain = GitHubDomain(saved: signIn.account.domain) else {
            AppLog.error(LogTag.auth("copilot"), "\(signIn.account.cardID) has a saved domain that is not a GHE.com address; not sending its sign-in")
            throw ProviderError.unavailable(GitHubDomain.invalidSavedMessage)
        }
        let response = try await CopilotUsageClient(http: signIn.http).fetchUsage(token: tokens.accessToken, domain: domain)
        try ProviderError.requireSuccess(response, kind: .copilot)
        return try CopilotUsageMapper.map(response)
    }
}

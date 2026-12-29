import Foundation

struct VercelUsageSource: UsageSource {
    let signIn: AccountSignIn

    /// A sign-in names its team on each read; an API key belongs to one team and names none.
    func read(_ credential: AccountCredential) async throws -> ProviderUsage {
        let client = VercelUsageClient(http: signIn.http)
        let response: HTTPResponse
        if case .apiKey(let key) = credential {
            response = try await client.fetchCredits(token: key, teamID: nil)
            if ProviderError.isAuthFailure(response) { throw ProviderError.keyRejected("Vercel rejected the API key.") }
        } else {
            response = try await signIn.authorizedRead(credential, grant: VercelLogin.refresh) { tokens in
                try await client.fetchCredits(token: tokens.accessToken, teamID: tokens.extras[VercelLogin.teamKey])
            }.response
        }
        try ProviderError.requireSuccess(response, kind: .vercel)
        return try VercelUsageMapper.map(response.body)
    }
}

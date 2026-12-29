import Foundation

struct AmpUsageSource: UsageSource {
    let signIn: AccountSignIn

    /// Amp's access token lasts five minutes, so nearly every read renews it first.
    func read(_ credential: AccountCredential) async throws -> ProviderUsage {
        let (_, response) = try await signIn.authorizedRead(credential, grant: AmpLogin.refresh) { tokens in
            try await AmpUsageClient(http: signIn.http).fetchBalance(accessToken: tokens.accessToken)
        }
        try ProviderError.requireSuccess(response, kind: .amp)
        return try AmpUsageMapper.map(response.body)
    }
}

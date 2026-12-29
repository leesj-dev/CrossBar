import Foundation

struct DevinUsageSource: UsageSource {
    let signIn: AccountSignIn

    func read(_ credential: AccountCredential) async throws -> ProviderUsage {
        guard case .oauth(let tokens) = credential else { throw ProviderError.invalidResponse }
        let response = try await DevinUsageClient(http: signIn.http).fetchUserStatus(tokens)
        try ProviderError.requireSuccess(response, kind: .devin)
        return try DevinUsageMapper.map(response.body)
    }
}

import Foundation

/// OpenCode Console's device sign-in, under the OpenCode CLI's own public client: the flow `opencode` runs to
/// connect a Console account. The token is scoped to the workspace picked on the confirm page and reads
/// both Go usage and the Go plan; the account takes the member's email, and each workspace is its own account.
struct OpenCodeLogin: ProviderLogin {
    static let clientID = "opencode-cli"
    static let tokenURL = URL(string: "https://opencode.ai/console/auth/device/token")!
    /// Where the sign-in keeps the workspace it chose; every read names it.
    static let orgKey = "org_id"
    let http: any HTTPClient

    func login(prompt: @Sendable (LoginPrompt) async -> Void, pastedCode: AsyncStream<String>) async throws -> (label: String, credential: AccountCredential) {
        let token = try await deviceAuthorization(
            provider: "OpenCode",
            startURL: URL(string: "https://opencode.ai/console/auth/device/code")!,
            tokenURL: Self.tokenURL,
            clientID: Self.clientID,
            scopes: nil,
            startFields: ["supports_org_scope": "true"],
            deniedMessage: "OpenCode device sign-in was denied.",
            http: http,
            prompt: prompt
        )
        guard let orgID = token.orgID else { throw LoginError.invalidResponse }
        let response = try await LoginHTTP.get(
            URL(string: "https://opencode.ai/console/api/user")!, bearerToken: token.accessToken, using: http, headers: ["x-org-id": orgID]
        )
        let user = try LoginHTTP.decode(OpenCodeUser.self, from: response)
        let extras = [OAuthTokens.identityKey: "opencode:\(user.id):\(orgID)", Self.orgKey: orgID]
        return (user.email, .oauth(token.tokens(extras: extras)))
    }
}

private struct OpenCodeUser: Decodable {
    let id: String
    let email: String
}

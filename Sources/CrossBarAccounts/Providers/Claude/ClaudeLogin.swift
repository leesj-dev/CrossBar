import Foundation

struct ClaudeLogin: ProviderLogin {
    static let clientID = String(data: Data(base64Encoded: "OWQxYzI1MGEtZTYxYi00NGQ5LTg4ZWQtNTk0NGQxOTYyZjVl")!, encoding: .utf8)!
    static let authorizeURL = URL(string: "https://claude.ai/oauth/authorize")!
    static let tokenURL = URL(string: "https://platform.claude.com/v1/oauth/token")!
    /// `/api/oauth/usage` and `/api/oauth/profile` gate on `user:profile`. Spending a reset
    /// (`reset_rate_limits`) also needs `user:inference`: Anthropic answers a `user:profile`-only token there
    /// with a 401. Claude Code asks for both. The refresh grant sends the same string.
    static let scopes = "user:profile user:inference"
    /// What a sign-in from before `user:inference` holds; its refresh falls back to this.
    static let profileOnlyScopes = "user:profile"
    let http: any HTTPClient

    func login(prompt: @Sendable (LoginPrompt) async -> Void, pastedCode: AsyncStream<String>) async throws -> (label: String, credential: AccountCredential) {
        let pkce = PKCE.generate()
        let state = UUID().uuidString
        let server = try await LoopbackCallbackServer.start(state: state)
        let code = try await authorizeInBrowser(
            Self.authorizeURL, clientID: Self.clientID, scopes: Self.scopes, state: state, pkce: pkce, server: server,
            extraQuery: [URLQueryItem(name: "code", value: "true")],
            prompt: prompt, pastedCode: pastedCode
        )
        let response = try await LoginHTTP.postJSON(Self.tokenURL, fields: [
            "grant_type": "authorization_code",
            "client_id": Self.clientID,
            "code": code,
            "state": state,
            "redirect_uri": server.redirectURI,
            "code_verifier": pkce.verifier
        ], using: http)
        let token = try LoginHTTP.decode(OAuthTokenResponse.self, from: response)
        let info: ClaudeProfileResponse
        do {
            let profile = try await LoginHTTP.get(ClaudeUsageClient.profileURL, bearerToken: token.accessToken, using: http)
            info = try LoginHTTP.decode(ClaudeProfileResponse.self, from: profile)
        } catch {
            AppLog.error(LogTag.auth("claude"), "profile read failed after the token exchange: \(error.localizedDescription)")
            throw LoginError.failed("Claude didn’t return your profile. Click Try Again to sign in again.")
        }
        let identity = ClaudeAccountProfile.identity(accountUUID: info.account.uuid, organizationUUID: info.organization?.uuid)
        return (info.account.email ?? info.email ?? "Claude Account", .oauth(token.tokens(extras: [OAuthTokens.identityKey: identity])))
    }
}

private struct ClaudeProfileResponse: Decodable {
    struct Account: Decodable { let email: String?; let uuid: String }
    struct Organization: Decodable { let uuid: String? }
    let account: Account
    let organization: Organization?
    let email: String?
}

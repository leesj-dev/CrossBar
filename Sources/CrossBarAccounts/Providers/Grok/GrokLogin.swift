import CrossBarSystem
import Foundation

struct GrokLogin: ProviderLogin {
    static let clientID = "b1a00492-073a-47ea-816f-4c329264a828"
    static let tokenURL = URL(string: "https://auth.x.ai/oauth2/token")!
    static let scopes = "openid email offline_access grok-cli:access"
    let http: any HTTPClient

    func login(prompt: @Sendable (LoginPrompt) async -> Void, pastedCode: AsyncStream<String>) async throws -> (label: String, credential: AccountCredential) {
        let token = try await deviceAuthorization(
            provider: "xAI",
            startURL: URL(string: "https://auth.x.ai/oauth2/device/code")!,
            tokenURL: Self.tokenURL,
            clientID: Self.clientID,
            scopes: Self.scopes,
            deniedMessage: "xAI device sign-in failed.",
            http: http,
            prompt: prompt
        )
        let claims = jwtPayloadData(token.accessToken).flatMap { try? JSONDecoder().decode(GrokIDClaims.self, from: $0) }
        return (claims?.email ?? "Grok Account", .oauth(token.tokens(extras: (claims?.sub ?? claims?.email).map { [OAuthTokens.identityKey: $0] } ?? [:])))
    }
}

private struct GrokIDClaims: Decodable {
    let sub: String?
    let email: String?
}

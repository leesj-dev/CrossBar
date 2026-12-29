import CrossBarSystem
import Foundation

/// Amp's device sign-in, the server-side flow `amp login` runs on ampcode.com: it names no client, and
/// Amp's confirm page knows only the codes this flow hands out. The token is a WorkOS token that renews
/// under the Amp CLI's own public client. The account takes the address Amp's usage text reports for it,
/// so the sign-in proves it can read usage.
struct AmpLogin: ProviderLogin {
    static let clientID = "client_01JNSEYM3V0J5AXK4YXNXRXTGP"
    static let authenticateURL = URL(string: "https://authapi.ampcode.com/user_management/authenticate")!
    let http: any HTTPClient

    func login(prompt: @Sendable (LoginPrompt) async -> Void, pastedCode: AsyncStream<String>) async throws -> (label: String, credential: AccountCredential) {
        let token = try await deviceAuthorization(
            provider: "Amp",
            startURL: URL(string: "https://ampcode.com/api/auth/cli-device-authorization")!,
            tokenURL: URL(string: "https://ampcode.com/api/auth/cli-device-token")!,
            clientID: nil,
            scopes: nil,
            deniedMessage: "Amp device sign-in was denied.",
            http: http,
            prompt: prompt
        )
        // Without it the sign-in ends in minutes, and could replace one that lasts.
        guard token.refreshToken?.nilIfEmpty != nil else { throw LoginError.invalidResponse }
        let balance = try await AmpUsageClient(http: http).fetchBalance(accessToken: token.accessToken)
        try ProviderError.requireSuccess(balance, kind: .amp)
        let userID = jwtPayload(token.accessToken)?["sub"] as? String
        return (AmpUsageMapper.email(balance.body) ?? ProviderKind.amp.displayName, .oauth(OAuthTokens(
            accessToken: token.accessToken,
            refreshToken: token.refreshToken,
            expiresAt: ProviderParse.jwtExpiry(token.accessToken),
            extras: userID.map { [OAuthTokens.identityKey: "amp:\($0)"] } ?? [:]
        )))
    }
}

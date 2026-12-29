import Foundation

/// Muse Code's device sign-in, under the Muse CLI's own public client: Meta registers no other clients.
/// It sends no scope: the usage read needs none, and the device endpoint refuses `openid`. The sign-in
/// returns a `dca:` token with no refresh token, and the account takes the email Muse reports for it.
struct MuseLogin: ProviderLogin {
    static let clientID = "1031625952748946"
    let http: any HTTPClient

    func login(prompt: @Sendable (LoginPrompt) async -> Void, pastedCode: AsyncStream<String>) async throws -> (label: String, credential: AccountCredential) {
        let token = try await deviceAuthorization(
            provider: "Meta",
            startURL: URL(string: "https://auth.meta.com/oidc/device/authorization/")!,
            tokenURL: URL(string: "https://auth.meta.com/oidc/device/token/")!,
            clientID: Self.clientID,
            scopes: nil,
            deniedMessage: "Meta device sign-in was denied.",
            http: http,
            prompt: prompt
        )
        let email = try await MuseUsageClient(http: http).account(token: token.accessToken).email?.trimmingCharacters(in: .whitespaces).nilIfEmpty
        return (email ?? ProviderKind.muse.displayName, .oauth(OAuthTokens(
            accessToken: token.accessToken,
            extras: email.map { [OAuthTokens.identityKey: "muse:\($0)"] } ?? [:]
        )))
    }
}

import Foundation

struct CursorLogin: ProviderLogin {
    let http: any HTTPClient

    func login(prompt: @Sendable (LoginPrompt) async -> Void, pastedCode: AsyncStream<String>) async throws -> (label: String, credential: AccountCredential) {
        let pkce = PKCE.generate()
        let uuid = UUID().uuidString
        var components = URLComponents(string: "https://cursor.com/loginDeepControl")!
        components.queryItems = [
            URLQueryItem(name: "challenge", value: pkce.challenge),
            URLQueryItem(name: "uuid", value: uuid),
            URLQueryItem(name: "mode", value: "login"),
            URLQueryItem(name: "redirectTarget", value: "cli")
        ]
        guard let authorizeURL = components.url else { throw LoginError.invalidResponse }
        await prompt(.browser(authorizeURL, acceptsPastedCode: false))
        let token: CursorTokenResponse = try await DeviceCodePoller.poll(interval: 2, expiresIn: 300) { [http] in
            var poll = URLComponents(string: "https://api2.cursor.sh/auth/poll")!
            poll.queryItems = [
                URLQueryItem(name: "uuid", value: uuid),
                URLQueryItem(name: "verifier", value: pkce.verifier)
            ]
            guard let url = poll.url else { return .failed("Grok Build sign-in URL was invalid.") }
            let response = try await LoginHTTP.get(url, using: http)
            if response.isSuccess,
               let token = try? LoginHTTP.decode(CursorTokenResponse.self, from: response),
               !token.accessToken.isEmpty, !token.refreshToken.isEmpty {
                return .complete(token)
            }
            if response.statusCode == 404 || response.statusCode == 202 { return .pending }
            return .retrying(response) ?? .failed("Grok Build sign-in failed.")
        }
        let userID = CursorUsageClient.session(from: token.accessToken)?.userID
        return (await profileName(accessToken: token.accessToken) ?? "Grok Build Account", .oauth(OAuthTokens(
            accessToken: token.accessToken,
            refreshToken: token.refreshToken,
            expiresAt: ProviderParse.jwtExpiry(token.accessToken),
            extras: userID.map { [OAuthTokens.identityKey: "cursor:\($0)"] } ?? [:]
        )))
    }

    private func profileName(accessToken: String) async -> String? {
        do {
            guard let response = try await CursorUsageClient(http: http).fetchProfile(accessToken: accessToken) else {
                throw LoginError.invalidResponse
            }
            let profile = try LoginHTTP.decode(CursorProfile.self, from: response)
            return [profile.email, profile.name].compactMap { $0 }.first { !$0.isEmpty }
        } catch {
            AppLog.warn(LogTag.auth("cursor"), "profile read failed, naming the account Grok Build Account: \(error.localizedDescription)")
            return nil
        }
    }
}

private struct CursorTokenResponse: Decodable, Sendable {
    let accessToken: String
    let refreshToken: String
}

struct CursorProfile: Decodable {
    let email: String?
    let name: String?
}

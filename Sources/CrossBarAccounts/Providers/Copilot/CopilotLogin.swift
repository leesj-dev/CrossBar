import Foundation

struct CopilotLogin: ProviderLogin {
    static let clientID = String(data: Data(base64Encoded: "SXYxLmI1MDdhMDhjODdlY2ZlOTg=")!, encoding: .utf8)!
    /// The scope Copilot's own sign-in asks for, known to read `/copilot_internal/user`. GitHub's `/user`
    /// names the account with any token; whether the quota read works with no scope at all is unverified.
    static let scopes = "read:user"
    var domain = GitHubDomain.github
    let http: any HTTPClient

    func login(prompt: @Sendable (LoginPrompt) async -> Void, pastedCode: AsyncStream<String>) async throws -> (label: String, credential: AccountCredential) {
        do {
            return try await signIn(prompt: prompt)
        } catch let error as URLError {
            guard case .enterprise(let host) = domain else { throw error }
            AppLog.warn(LogTag.auth("copilot"), "could not reach \(host): URLError \(error.code.rawValue)")
            throw ProviderError.unavailable("Couldn’t reach \(host). Check the address and your connection.")
        }
    }

    private func signIn(prompt: @Sendable (LoginPrompt) async -> Void) async throws -> (label: String, credential: AccountCredential) {
        let token = try await deviceAuthorization(
            provider: "GitHub",
            startURL: domain.webURL("/login/device/code"),
            tokenURL: domain.webURL("/login/oauth/access_token"),
            clientID: Self.clientID,
            scopes: Self.scopes,
            headers: ["User-Agent": "CrossBar"],
            deniedMessage: "GitHub device sign-in was denied.",
            http: http,
            prompt: prompt
        )
        let profile = try await LoginHTTP.get(domain.apiURL("/user"), bearerToken: token.accessToken, using: http, headers: [
            "Accept": "application/vnd.github+json",
            "User-Agent": "CrossBar",
            "X-GitHub-Api-Version": "2022-11-28"
        ])
        let user = try LoginHTTP.decode(GitHubUser.self, from: profile)
        let userID = user.id.map(String.init) ?? user.login
        var identity = "github:\(userID)"
        if case .enterprise(let host) = domain {
            try await requireSeat(token: token.accessToken, login: user.login)
            // The same user id on two domains is two accounts.
            identity = "github:\(host):\(userID)"
        }
        return (user.login, .oauth(OAuthTokens(accessToken: token.accessToken, extras: [OAuthTokens.identityKey: identity])))
    }

    /// An enterprise sign-in reads usage once, so an account without a Copilot seat is never added.
    private func requireSeat(token: String, login: String) async throws {
        let usage = try await CopilotUsageClient(http: http).fetchUsage(token: token, domain: domain)
        guard !usage.isSuccess else { return }
        AppLog.warn(LogTag.auth("copilot"), "seat check on \(domain.host) failed with HTTP \(usage.statusCode)")
        if ProviderError.isAuthFailure(usage) || usage.statusCode == 404 {
            throw ProviderError.unavailable("\(login) has no Copilot seat on \(domain.host). Ask your GitHub admin for one, then try again.")
        }
        throw ProviderError.failed(usage)
    }
}

/// Adds an organization's Copilot billing as its own account, checked with one read of the report.
struct CopilotOrganizationLogin: ProviderLogin {
    let organization: String
    let http: any HTTPClient

    func login(prompt: @Sendable (LoginPrompt) async -> Void, pastedCode: AsyncStream<String>) async throws -> (label: String, credential: AccountCredential) {
        var iterator = pastedCode.makeAsyncIterator()
        guard let value = await iterator.next() else { throw LoginError.cancelled }
        let token = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw LoginError.invalidCode }
        _ = try await CopilotUsageClient(http: http).organizationUsage(organization, token: token)
        return (organization, .apiKey(token))
    }
}

private struct GitHubUser: Decodable {
    let id: Int?
    let login: String
}

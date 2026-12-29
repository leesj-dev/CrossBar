import Foundation

@MainActor
final class OpenCodeUsageSource: SnapshotRestoring, HourlyReading {
    private let signIn: AccountSignIn
    private var planRead = SecondaryRead<String>()

    init(signIn: AccountSignIn) {
        self.signIn = signIn
    }

    /// An account added with an API key reads usage alone; the API key can't read the plan.
    func read(_ credential: AccountCredential) async throws -> ProviderUsage {
        let client = OpenCodeUsageClient(http: signIn.http)
        var tokens: OAuthTokens?
        let response: HTTPResponse
        if case .apiKey(let key) = credential {
            response = try await client.fetchUsage(token: key, orgID: nil)
        } else {
            let read = try await signIn.authorizedRead(credential, grant: OpenCodeLogin.refresh) { tokens in
                try await client.fetchUsage(token: tokens.accessToken, orgID: tokens.extras[OpenCodeLogin.orgKey])
            }
            tokens = read.tokens
            response = read.response
        }
        if response.statusCode == 403, OpenCodeUsageMapper.errorType(in: response) == "EntitlementError" {
            throw ProviderError.unavailable("No OpenCode Go subscription on this account.")
        }
        try ProviderError.requireSuccess(response, kind: .opencodeGo)
        let lines = try OpenCodeUsageMapper.meterLines(response)
        if let tokens, planRead.isDue(at: signIn.now()) {
            var plan: String?
            do {
                let status = try await client.fetchGoStatus(accessToken: tokens.accessToken, orgID: tokens.extras[OpenCodeLogin.orgKey])
                try ProviderError.requireSuccess(status, kind: .opencodeGo)
                plan = try OpenCodeUsageMapper.plan(goStatus: status.body)
            } catch {
                AppLog.warn(LogTag.plugin("opencode"), "plan lookup failed; retrying in an hour: \(error.localizedDescription)")
            }
            planRead.record(plan, at: signIn.now())
        }
        return ProviderUsage(plan: planRead.value, lines: lines)
    }

    func restore(_ snapshot: AccountSnapshot) {
        guard let plan = snapshot.plan else { return }
        planRead.record(plan, at: signIn.now())
        planRead.forget()
    }

    func forgetHourlyReads() {
        planRead.forget()
    }
}

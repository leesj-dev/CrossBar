import Foundation

extension CursorLogin {
    /// Cursor's access token is a 60-day JWT that is also its refresh token, so the sign-in dies at that
    /// JWT's `exp`. Refreshing a week early keeps the account alive when the Mac is off around expiry.
    static let renewalLead: TimeInterval = 7 * 86_400

    /// Trades the refresh token at `/oauth/token` for a new 60-day access token. Cursor answers with
    /// `access_token` and no `refresh_token`; the new JWT then works as the next refresh token, the same
    /// way the login poll pairs them. `shouldLogout` means Cursor ended the session.
    static func refresh(_ refreshToken: String, http: any HTTPClient, now: Date) async throws -> OAuthGrant {
        let response = try await LoginHTTP.postJSON(CursorUsageClient.refreshURL, fields: [
            "grant_type": "refresh_token",
            "client_id": CursorUsageClient.clientID,
            "refresh_token": refreshToken
        ], using: http)
        if ProviderParse.jsonObject(response.body)?["shouldLogout"] as? Bool == true { throw ProviderError.signInExpired(.cursor) }
        let token = try OAuthTokenResponse(renewal: response, kind: .cursor)
        return OAuthGrant(
            accessToken: token.accessToken, refreshToken: token.refreshToken ?? token.accessToken,
            expiresAt: ProviderParse.jwtExpiry(token.accessToken))
    }
}

struct CursorSession: Equatable, Sendable {
    var userID: String
    var sessionToken: String
}

struct CursorUsageClient: Sendable {
    static let usageURL = URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/GetCurrentPeriodUsage")!
    static let grokBotUsageURL = URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/GetSandUsageStatus")!
    static let planURL = URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/GetPlanInfo")!
    static let refreshURL = URL(string: "https://api2.cursor.sh/oauth/token")!
    static let creditsURL = URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/GetCreditGrantsBalance")!
    static let complatCreditBalanceURL = URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/GetComplatCreditBalance")!
    static let usageStatusURL = URL(string: "https://cursor.com/api/dashboard/v2/usage-status?scope=user")!
    static let restUsageURL = URL(string: "https://cursor.com/api/usage")!
    static let usageSummaryURL = URL(string: "https://cursor.com/api/usage-summary")!
    static let stripeURL = URL(string: "https://cursor.com/api/auth/stripe")!
    static let profileURL = URL(string: "https://cursor.com/api/auth/me")!
    static let clientID = "KbZUR41cY7W6zRSdpSUJ7I7mLYBKOCmB"

    var http: any HTTPClient

    func fetchUsage(accessToken: String) async throws -> HTTPResponse {
        try await connectPost(Self.usageURL, accessToken: accessToken)
    }

    func fetchGrokBotUsage(accessToken: String) async throws -> HTTPResponse {
        try await connectPost(Self.grokBotUsageURL, accessToken: accessToken)
    }

    func fetchPlan(accessToken: String) async throws -> HTTPResponse {
        try await connectPost(Self.planURL, accessToken: accessToken)
    }

    func fetchCredits(accessToken: String) async throws -> HTTPResponse {
        try await connectPost(Self.creditsURL, accessToken: accessToken)
    }

    /// The prepaid credit balance of an account whose Cursor, X and Grok plans are merged.
    func fetchComplatCreditBalance(accessToken: String) async throws -> HTTPResponse {
        try await connectPost(Self.complatCreditBalanceURL, accessToken: accessToken)
    }

    /// The month's additional usage and its limit, as the dashboard's Additional usage card shows them.
    func fetchUsageStatus(accessToken: String) async throws -> HTTPResponse? {
        try await sessionGet(Self.usageStatusURL, accessToken: accessToken)
    }

    func fetchRequestBasedUsage(accessToken: String) async throws -> HTTPResponse? {
        guard let session = Self.session(from: accessToken) else { return nil }
        var components = URLComponents(url: Self.restUsageURL, resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "user", value: session.userID)]
        guard let url = components?.url else { return nil }

        return try await http.send(HTTPRequest(
            method: "GET",
            url: url,
            headers: ["Cookie": "WorkosCursorSessionToken=\(session.sessionToken)"],
            timeout: 10
        ))
    }

    func fetchUsageSummary(accessToken: String) async throws -> HTTPResponse? {
        try await sessionGet(Self.usageSummaryURL, accessToken: accessToken)
    }

    func fetchStripeBalance(accessToken: String) async throws -> HTTPResponse? {
        try await sessionGet(Self.stripeURL, accessToken: accessToken)
    }

    func fetchProfile(accessToken: String) async throws -> HTTPResponse? {
        try await sessionGet(Self.profileURL, accessToken: accessToken)
    }

    /// One page of the usage events between `start` and `end`, both inclusive, as the account's Usage page lists them.

    private func sessionGet(_ url: URL, accessToken: String) async throws -> HTTPResponse? {
        guard let session = Self.session(from: accessToken) else { return nil }
        return try await http.send(HTTPRequest(
            method: "GET",
            url: url,
            headers: ["Cookie": "WorkosCursorSessionToken=\(session.sessionToken)"],
            timeout: 10
        ))
    }

    private func connectPost(_ url: URL, accessToken: String) async throws -> HTTPResponse {
        try await http.send(HTTPRequest(
            method: "POST",
            url: url,
            headers: [
                "Authorization": "Bearer \(accessToken)",
                "Content-Type": "application/json",
                "Connect-Protocol-Version": "1"
            ],
            body: Data("{}".utf8),
            timeout: 10
        ))
    }

    static func session(from accessToken: String) -> CursorSession? {
        guard let subject = ProviderParse.jwtPayload(accessToken)?["sub"] as? String else { return nil }
        let trimmedSubject = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSubject.isEmpty else { return nil }
        let parts = trimmedSubject.split(separator: "|", omittingEmptySubsequences: false)
        let userID = String(parts.count > 1 ? parts[1] : parts[0])
        guard !userID.isEmpty else { return nil }
        return CursorSession(userID: userID, sessionToken: "\(userID)%3A%3A\(accessToken)")
    }
}

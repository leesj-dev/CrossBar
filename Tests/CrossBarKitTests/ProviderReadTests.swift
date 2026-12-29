import Foundation
import os
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

/// One usage read through an account's runtime, for the providers that `UnauthorizedUsageReadTests`,
/// `OAuthRefreshPersistenceTests` and `ProviderErrorBoundaryTests` leave out.
@MainActor
final class ProviderReadTests: XCTestCase {
    private nonisolated static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private nonisolated static let grokUsage = #"""
    {"config":{"creditUsagePercent":42.5,"onDemandCap":{"val":2500},
     "currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","start":"2027-01-12T00:00:00Z","end":"2027-01-19T00:00:00Z"}}}
    """#
    private nonisolated static let openCodeUsage = #"{"usage":{"rolling":{"percent":12,"resetsAt":"2027-01-15T13:30:00Z"},"weekly":{"percent":8,"resetsAt":"2027-01-18T00:00:00Z"},"monthly":{"percent":40,"resetsAt":"2027-02-04T11:18:32Z"}}}"#
    private nonisolated static let ampUsage = #"{"ok":true,"result":{"displayText":"Individual credits: $5 remaining"}}"#

    private struct Reader {
        let runtime: AccountRuntime
        let http: RoutingHTTPClient
        let vault: InMemoryCredentialVault
        let id: UUID

        var stored: OAuthTokens? {
            guard case .oauth(let tokens)? = try? vault.load(id) else { return nil }
            return tokens
        }

        func authorizations(_ url: URL) -> [String?] { http.requests.filter { $0.url == url }.map { $0.headers["Authorization"] } }
    }

    private func account(
        _ kind: ProviderKind, _ credential: AccountCredential?, organization: String? = nil,
        now: @escaping () -> Date = { ProviderReadTests.now },
        answer: @escaping @Sendable (HTTPRequest) async throws -> HTTPResponse
    ) throws -> Reader {
        let account = Account(kind: kind, label: "Work", organization: organization)
        let vault = InMemoryCredentialVault()
        if let credential { try vault.save(credential, for: account.id) }
        let http = RoutingHTTPClient(handler: answer)
        return Reader(
            runtime: AccountRuntime(account: account, vault: vault, http: http, now: now), http: http, vault: vault, id: account.id)
    }

    // MARK: Renewing the sign-in

    private struct Renewing {
        let kind: ProviderKind
        let tokenURL: URL
        let usageURL: URL
        let usage: String
    }

    private static let renewing = [
        Renewing(kind: .grok, tokenURL: GrokLogin.tokenURL, usageURL: GrokUsageClient.creditsConfigURL, usage: grokUsage),
        Renewing(kind: .opencodeGo, tokenURL: OpenCodeLogin.tokenURL, usageURL: OpenCodeUsageClient.usageURL, usage: openCodeUsage),
        Renewing(kind: .amp, tokenURL: AmpLogin.authenticateURL, usageURL: AmpUsageClient.balanceURL, usage: ampUsage)
    ]

    /// An account whose token endpoint grants `grant` and whose usage read number n is answered with `usage(n)`.
    private func account(
        _ provider: Renewing, expiresAt: Date?,
        grant: HTTPResponse = .json(#"{"access_token":"new-access","refresh_token":"new-refresh","expires_in":3600}"#),
        usage: @escaping @Sendable (Int) -> HTTPResponse
    ) throws -> Reader {
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let tokens = OAuthTokens(
            accessToken: "old-access", refreshToken: "old-refresh", expiresAt: expiresAt,
            extras: [OAuthTokens.identityKey: "someone", OpenCodeLogin.orgKey: "wrk_01"])
        return try account(provider.kind, .oauth(tokens)) { request in
            switch request.url {
            case provider.tokenURL: grant
            case provider.usageURL: usage(reads.withLock { $0 += 1; return $0 })
            default: .json("{}", status: 404)
            }
        }
    }

    func testA401RenewsTheSignInOnceAndRetriesTheRead() async throws {
        for provider in Self.renewing {
            let account = try account(provider, expiresAt: nil) { $0 == 1 ? .json("{}", status: 401) : .json(provider.usage) }

            _ = try await account.runtime.refresh().get()

            XCTAssertEqual(account.authorizations(provider.usageURL), ["Bearer old-access", "Bearer new-access"], "\(provider.kind)")
            XCTAssertEqual(account.http.requests.count { $0.url == provider.tokenURL }, 1, "\(provider.kind)")
            XCTAssertEqual(account.stored?.accessToken, "new-access", "\(provider.kind)")
            XCTAssertEqual(account.stored?.refreshToken, "new-refresh", "\(provider.kind)")
            XCTAssertEqual(
                account.stored?.extras, [OAuthTokens.identityKey: "someone", OpenCodeLogin.orgKey: "wrk_01"],
                "\(provider.kind): what the sign-in said about the account stays")
        }
    }

    func testASecond401IsTheExpiredSignInAndKeepsWhatWasGranted() async throws {
        for provider in Self.renewing {
            let account = try account(provider, expiresAt: nil) { _ in .json("{}", status: 401) }

            let failure = await account.runtime.refresh().failure

            XCTAssertEqual(
                failure?.message, "\(provider.kind.displayName) sign-in expired. Sign in again to keep reading usage.", "\(provider.kind)")
            XCTAssertEqual(account.http.requests.map(\.url), [provider.usageURL, provider.tokenURL, provider.usageURL], "\(provider.kind)")
            XCTAssertEqual(account.stored?.refreshToken, "new-refresh", "\(provider.kind)")
        }
    }

    func testNoOtherAnswerRenewsTheSignIn() async throws {
        for provider in Self.renewing {
            for status in [403, 429, 500] {
                let account = try account(provider, expiresAt: nil) { _ in .json("{}", status: status) }
                let failure = await account.runtime.refresh().failure
                XCTAssertNotNil(failure, "\(provider.kind) \(status)")
                XCTAssertEqual(account.http.requests.map(\.url), [provider.usageURL], "\(provider.kind) \(status)")
            }
        }
    }

    /// Cursor refuses an old token with a 403 as well.
    func testCursorRenewsTheSignInOnA403Too() async throws {
        let account = try account(.cursor, .oauth(OAuthTokens(accessToken: "old-access", refreshToken: "old-refresh"))) { request in
            if request.url == CursorUsageClient.refreshURL { return .json(#"{"access_token":"new-access"}"#) }
            return .json("{}", status: 403)
        }

        _ = await account.runtime.refresh()

        XCTAssertEqual(account.authorizations(CursorUsageClient.usageURL), ["Bearer old-access", "Bearer new-access"])
    }

    func testGrokAndOpenCodeRenewATokenThatIsAboutToExpireBeforeTheRead() async throws {
        let clientIDs: [ProviderKind: String] = [.grok: GrokLogin.clientID, .opencodeGo: OpenCodeLogin.clientID]
        for provider in Self.renewing where clientIDs[provider.kind] != nil {
            // The answer names no new refresh token, so the old one stays.
            let account = try account(
                provider, expiresAt: Self.now.addingTimeInterval(60), grant: .json(#"{"access_token":"new-access","expires_in":3600}"#)
            ) { _ in .json(provider.usage) }

            _ = try await account.runtime.refresh().get()

            let renewal = try XCTUnwrap(account.http.requests.first)
            XCTAssertEqual(renewal.url, provider.tokenURL, "\(provider.kind)")
            XCTAssertEqual(renewal.method, "POST")
            XCTAssertEqual(renewal.headers["Content-Type"], "application/x-www-form-urlencoded")
            var form = URLComponents()
            form.percentEncodedQuery = String(decoding: renewal.body ?? Data(), as: UTF8.self)
            XCTAssertEqual(
                Set(form.queryItems ?? []), [
                    URLQueryItem(name: "grant_type", value: "refresh_token"), URLQueryItem(name: "refresh_token", value: "old-refresh"),
                    URLQueryItem(name: "client_id", value: clientIDs[provider.kind])
                ], "\(provider.kind)")
            XCTAssertEqual(account.authorizations(provider.usageURL), ["Bearer new-access"], "\(provider.kind)")
            XCTAssertEqual(account.stored?.accessToken, "new-access", "\(provider.kind)")
            XCTAssertEqual(account.stored?.refreshToken, "old-refresh", "\(provider.kind)")
            XCTAssertEqual(account.stored?.expiresAt, Self.now.addingTimeInterval(3600), "\(provider.kind)")
        }
    }

    func testARefusedRenewalKeepsTheStoredSignInAndReadsNothing() async throws {
        for provider in Self.renewing {
            let account = try account(
                provider, expiresAt: Self.now.addingTimeInterval(-1), grant: .json(#"{"error":"invalid_grant"}"#, status: 400)
            ) { _ in .json(provider.usage) }

            let failure = await account.runtime.refresh().failure

            XCTAssertEqual(failure?.message, ProviderError.signInExpired(provider.kind).localizedDescription, "\(provider.kind)")
            XCTAssertEqual(account.http.requests.map(\.url), [provider.tokenURL], "\(provider.kind)")
            XCTAssertEqual(account.stored?.accessToken, "old-access", "\(provider.kind)")
            XCTAssertEqual(account.stored?.refreshToken, "old-refresh", "\(provider.kind)")
        }
    }

    // MARK: Failures

    func testEveryProviderSaysWhyItCouldNotBeRead() async throws {
        let oauth = AccountCredential.oauth(OAuthTokens(accessToken: "access")), key = AccountCredential.apiKey("key")
        func expired(_ name: String) -> String { "\(name) sign-in expired. Sign in again to keep reading usage." }
        func rejected(_ name: String) -> String { "\(name) rejected the API key. Replace it on the account's page." }
        let accounts: [(kind: ProviderKind, credential: AccountCredential, organization: String?, refused: String)] = [
            (.cursor, oauth, nil, expired("Grok Build")), (.amp, oauth, nil, expired("Amp")), (.copilot, oauth, nil, expired("Copilot")),
            (.copilot, key, "acme", "GitHub rejected the token. Replace it on the account's page."),
            (.devin, oauth, nil, expired("Devin")), (.grok, oauth, nil, expired("Grok")), (.muse, oauth, nil, expired("Muse Code")),
            (.ollama, key, nil, rejected("Ollama")), (.opencodeGo, oauth, nil, expired("OpenCode")),
            (.opencodeGo, key, nil, rejected("OpenCode")), (.openrouter, key, nil, rejected("OpenRouter")), (.zai, key, nil, rejected("Z.ai"))
        ]
        for (kind, credential, organization, refused) in accounts {
            func failure(_ answer: @escaping @Sendable (HTTPRequest) async throws -> HTTPResponse) async throws -> RefreshFailure? {
                await (try account(kind, credential, organization: organization, answer: answer)).runtime.refresh().failure
            }
            let name = "\(kind) with \(credential)"
            for status in [401, 403] {
                let answer = try await failure { _ in .json("{}", status: status) }
                XCTAssertEqual(answer, RefreshFailure(message: refused, kind: .refused), "\(name): \(status)")
            }
            let down = try await failure { _ in .json("<html>", status: 503) }
            XCTAssertEqual(down, RefreshFailure(message: "The provider request failed (HTTP 503).", kind: .refused), name)
            let limited = try await failure { _ in HTTPResponse(statusCode: 429, headers: ["retry-after": "120"], body: Data()) }
            XCTAssertEqual(limited?.kind, .rateLimited(retryAfter: 120), name)
            let offline = try await failure { _ in throw URLError(.notConnectedToInternet) }
            XCTAssertEqual(offline?.kind, .offline, name)
            let slow = try await failure { _ in throw URLError(.timedOut) }
            XCTAssertEqual(slow?.kind, .unreachable, name)
        }
    }

    func testAnAccountWithoutAKeychainItemIsNotAskedAbout() async throws {
        for (kind, message) in [
            (ProviderKind.grok, "Grok sign-in expired. Sign in again to keep reading usage."),
            (.zai, "Z.ai rejected the API key. Replace it on the account's page.")
        ] {
            let account = try account(kind, nil) { _ in .json("{}") }
            let failure = await account.runtime.refresh().failure
            XCTAssertEqual(failure?.message, message)
            XCTAssertTrue(account.http.requests.isEmpty, "\(kind)")
        }
    }

    // MARK: Grok

    func testGrokShowsItsWeeklyLimitItsPayAsYouGoCapAndItsPlan() async throws {
        let account = try account(.grok, .oauth(OAuthTokens(accessToken: "access"))) { request in
            request.url == GrokUsageClient.settingsURL ? .json(#"{"subscription_tier_display":" SuperGrok Heavy "}"#) : .json(Self.grokUsage)
        }

        let snapshot = try await account.runtime.refresh().get()

        XCTAssertEqual(snapshot.plan, "SuperGrok Heavy")
        XCTAssertNil(snapshot.notice)
        XCTAssertEqual(snapshot.lines, [
            .percent("Weekly limit", 42.5, resetsAt: Date(timeIntervalSince1970: 1_800_316_800), periodMs: MetricPeriod.weekMs),
            .badge(label: "Pay as you go", text: "$25 cap")
        ])
        XCTAssertEqual(account.http.requests.map(\.url.absoluteString), [
            "https://cli-chat-proxy.grok.com/v1/billing?format=credits", "https://cli-chat-proxy.grok.com/v1/settings"
        ])
        for request in account.http.requests {
            XCTAssertEqual(request.method, "GET")
            XCTAssertEqual(request.headers["Authorization"], "Bearer access")
            XCTAssertEqual(request.headers["X-XAI-Token-Auth"], "xai-grok-cli")
        }
    }

    func testGroksPlanIsReadOnceAnHourAndOutlivesAFailedRead() async throws {
        let clock = TestClock(Self.now), settings = TestSwitch(HTTPResponse.json(#"{"subscription_tier_display":"SuperGrok"}"#))
        let account = try account(.grok, .oauth(OAuthTokens(accessToken: "access")), now: { clock.now }) { request in
            request.url == GrokUsageClient.settingsURL ? settings.value : .json(Self.grokUsage)
        }
        func planReads() -> Int { account.http.requests.count { $0.url == GrokUsageClient.settingsURL } }

        _ = try await account.runtime.refresh().get()
        clock.set(Self.now.addingTimeInterval(59 * 60))
        _ = try await account.runtime.refresh().get()
        XCTAssertEqual(planReads(), 1)

        settings.value = .json("{}", status: 500)
        clock.set(Self.now.addingTimeInterval(60 * 60))
        let later = try await account.runtime.refresh().get()
        XCTAssertEqual(planReads(), 2)
        XCTAssertEqual(later.plan, "SuperGrok")
    }

    func testAGrokTeamAccountSaysItHasNoQuotaOfItsOwn() async throws {
        let account = try account(.grok, .oauth(OAuthTokens(accessToken: "access"))) { request in
            request.url == GrokUsageClient.settingsURL ? .json("{}") : .json(#"{"error":"No personal team for this user"}"#, status: 412)
        }

        let snapshot = try await account.runtime.refresh().get()

        XCTAssertEqual(snapshot.notice, "Grok team accounts have no personal quota.")
        XCTAssertTrue(snapshot.lines.isEmpty)
    }

    // MARK: OpenCode

    func testOpenCodesPlanIsReadWithTheRenewedToken() async throws {
        let expired = OAuthTokens(
            accessToken: "old-access", refreshToken: "old-refresh", expiresAt: Self.now.addingTimeInterval(-1),
            extras: [OpenCodeLogin.orgKey: "wrk_01"])
        let account = try account(.opencodeGo, .oauth(expired)) { request in
            switch request.url {
            case OpenCodeLogin.tokenURL: .json(#"{"access_token":"new-access","refresh_token":"new-refresh","expires_in":3600}"#)
            case OpenCodeUsageClient.goStatusURL: .json(#"{"product":"go"}"#)
            default: .json(Self.openCodeUsage)
            }
        }

        let snapshot = try await account.runtime.refresh().get()

        XCTAssertEqual(snapshot.plan, "Go")
        XCTAssertEqual(account.authorizations(OpenCodeUsageClient.goStatusURL), ["Bearer new-access"])
        XCTAssertEqual(account.http.requests.last?.headers["x-org-id"], "wrk_01")
    }

    func testAnOpenCodeAccountWithoutASubscriptionSaysSo() async throws {
        for credential in [AccountCredential.apiKey("key"), .oauth(OAuthTokens(accessToken: "access", refreshToken: "refresh"))] {
            let account = try account(.opencodeGo, credential) { _ in
                .json(#"{"type":"error","error":{"type":"EntitlementError","message":"required"}}"#, status: 403)
            }
            let failure = await account.runtime.refresh().failure
            XCTAssertEqual(failure?.message, "No OpenCode Go subscription on this account.")
            XCTAssertEqual(account.http.requests.count, 1)
        }
    }

    // MARK: Copilot and Z.ai

    func testACopilotSeatShowsItsPlanCreditsAndExtraUsage() async throws {
        let account = try account(.copilot, .oauth(OAuthTokens(accessToken: "access"))) { _ in
            .json(#"""
            {"copilot_plan":"individual_pro","quota_reset_date":"2027-02-01","quota_snapshots":{
             "premium_interactions":{"entitlement":300,"remaining":60,"percent_remaining":20,"overage_permitted":true,"overage_count":7},
             "chat":{"unlimited":true},"completions":{"entitlement":-1}}}
            """#)
        }

        let snapshot = try await account.runtime.refresh().get()

        XCTAssertEqual(snapshot.plan, "Individual Pro")
        XCTAssertEqual(snapshot.lines, [
            .percent("Credits", 80, resetsAt: Date(timeIntervalSince1970: 1_801_440_000), periodMs: MetricPeriod.monthMs),
            .values(label: "Extra Usage", values: [MetricValue(number: 7, kind: .count)])
        ])
        XCTAssertEqual(account.http.requests.first?.headers["Authorization"], "token access", "GitHub takes no Bearer here")
    }

    func testZaisPlanIsReadOnceAnHour() async throws {
        let clock = TestClock(Self.now)
        let account = try account(.zai, .apiKey("key"), now: { clock.now }) { request in
            switch request.url {
            case ZAIUsageClient.quotaURL: .json(#"{"data":{"limits":[{"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":4}]}}"#)
            case ZAIUsageClient.subscriptionURL: .json(#"{"data":[{"productName":"GLM Coding Pro"}]}"#)
            default: .json("{}", status: 404)
            }
        }

        _ = try await account.runtime.refresh().get()
        clock.set(Self.now.addingTimeInterval(59 * 60))
        let snapshot = try await account.runtime.refresh().get()

        XCTAssertEqual(snapshot.plan, "GLM Coding Pro")
        XCTAssertEqual(snapshot.lines, [.percent("Session", 4, periodMs: MetricPeriod.sessionMs)])
        XCTAssertEqual(account.authorizations(ZAIUsageClient.subscriptionURL), ["Bearer key"])

        clock.set(Self.now.addingTimeInterval(60 * 60))
        _ = try await account.runtime.refresh().get()
        XCTAssertEqual(account.authorizations(ZAIUsageClient.subscriptionURL).count, 2)
    }
}
